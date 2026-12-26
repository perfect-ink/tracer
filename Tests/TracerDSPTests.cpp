// Unit tests for Tracer's platform-free DSP: the timeline recording, the edit
// model, note tracing, the PSOLA playback renderer, scales and live correction. Plain C++20 with no
// framework, so they build anywhere with a compiler: `make test`.

#include "EditModel.hpp"
#include "KeyDetector.hpp"
#include "HeldNotes.hpp"
#include "LiveCorrector.hpp"
#include "Quantize.hpp"
#include "Resampler.hpp"
#include "NoteStateMachine.hpp"
#include "NoteTracer.hpp"
#include "OfflineTracer.hpp"
#include "PassAudio.hpp"
#include "PsolaRenderer.hpp"
#include "Biquad.hpp"
#include "HopAnalysis.hpp"
#include "Scale.hpp"
#include "SyntheticVocal.hpp"
#include "TimelineAudio.hpp"
#include "YinPitchDetector.hpp"

#include <cmath>
#include <cstdio>
#include <memory>
#include <random>
#include <vector>

namespace {

int failures = 0;

void check(bool condition, const char* what) {
    std::printf("%s %s\n", condition ? "ok  " : "FAIL", what);
    if (!condition) {
        ++failures;
    }
}

bool near(double a, double b, double tolerance) { return std::fabs(a - b) <= tolerance; }

constexpr double kRate = 48000.0;

double midiToHz(double note) { return 440.0 * std::pow(2.0, (note - 69.0) / 12.0); }

// Records `seconds` of a harmonic tone at `note` (with its pitch curve) from timeline 0.
void recordTone(TimelineAudio& audio, double note, double seconds) {
    const int64_t count = (int64_t)(seconds * kRate);
    std::vector<float> samples((size_t)count);
    const double hz = midiToHz(note);
    for (int64_t i = 0; i < count; ++i) {
        double phase = 2.0 * M_PI * hz * (double)i / kRate;
        samples[(size_t)i] = (float)(0.4 * std::sin(phase) + 0.2 * std::sin(2.0 * phase) + 0.1 * std::sin(3.0 * phase));
    }
    audio.loadAudio(0, samples.data(), count);
    for (int64_t hop = 0; hop * TimelineAudio::kHopSize < count; ++hop) {
        audio.writeCurve(hop, (float)note);
    }
}

std::unique_ptr<EditSnapshot> singleNote(double sourceStart, double sourceEnd, double start, double end,
                                         double pitch, double center, double regionEnd) {
    auto edits = std::make_unique<EditSnapshot>();
    TracerNoteData note;
    note.sourceStart = sourceStart;
    note.sourceEnd = sourceEnd;
    note.start = start;
    note.end = end;
    note.pitch = pitch;
    note.center = center;
    edits->notes[0] = note;
    edits->noteCount = 1;
    edits->regions[0] = {0.0, regionEnd};
    edits->regionCount = 1;
    return edits;
}

std::vector<float> renderSpan(PsolaRenderer& renderer, const TimelineAudio& audio, const EditSnapshot& edits,
                              double seconds, float liveValue = 0.0f) {
    const int block = 512;
    const int64_t total = (int64_t)(seconds * kRate);
    std::vector<float> out((size_t)total, 0.0f);
    std::vector<float> live(block, liveValue);
    for (int64_t start = 0; start < total; start += block) {
        int frames = (int)std::min<int64_t>(block, total - start);
        renderer.render(audio, edits, start, frames, live.data(), out.data() + start);
    }
    return out;
}

double detectHz(const std::vector<float>& signal, double atSeconds) {
    YinPitchDetector yin;
    yin.prepare(kRate, 2048);
    size_t start = (size_t)(atSeconds * kRate);
    PitchEstimate estimate = yin.analyze(signal.data() + start);
    return estimate.valid ? estimate.frequencyHz : 0.0;
}

double rms(const std::vector<float>& signal, double from, double to) {
    size_t a = (size_t)(from * kRate), b = (size_t)(to * kRate);
    double sum = 0.0;
    for (size_t i = a; i < b; ++i) {
        sum += (double)signal[i] * signal[i];
    }
    return std::sqrt(sum / (double)(b - a));
}

void testTimelineAudio() {
    auto audio = std::make_unique<TimelineAudio>();
    float samples[4] = {0.1f, 0.2f, 0.3f, 0.4f};

    check(!audio->write(100, samples, 4), "writing without allocated space drops audio");
    check(audio->sampleAt(100) == 0.0f, "unrecorded audio reads as silence");

    int64_t boundary = TimelineAudio::kChunkSamples - 2;
    audio->ensureAllocated(boundary, boundary + 4);
    check(audio->write(boundary, samples, 4), "writes across a chunk boundary once allocated");
    check(audio->sampleAt(boundary) == 0.1f && audio->sampleAt(boundary + 3) == 0.4f, "reads back across the boundary");

    audio->writeCurve(boundary / TimelineAudio::kHopSize, 57.5f);
    check(audio->curveAt(boundary) == 57.5f, "stores the pitch curve per hop");

    audio->clear(10.0);
    check(audio->sampleAt(boundary) == 0.0f, "clear removes the recording");
    audio->collectRetired(11.0);
    audio->collectRetired(13.0);
    check(!audio->isAllocated(boundary), "cleared space stays unallocated");
}

void testEditModel() {
    auto edits = std::make_unique<EditSnapshot>();
    check(edits->sourceTime(3.0) == 3.0, "with no notes, time runs one to one");

    TracerNoteData a;
    a.sourceStart = 1.0; a.sourceEnd = 2.0; a.start = 1.0; a.end = 3.0;  // stretched 2x
    TracerNoteData b;
    b.sourceStart = 3.0; b.sourceEnd = 4.0; b.start = 4.0; b.end = 5.0;  // moved 1 s later
    edits->notes[0] = a;
    edits->notes[1] = b;
    edits->noteCount = 2;

    check(near(edits->sourceTime(0.5), 0.5, 1e-9), "before the first note, time runs one to one");
    check(near(edits->sourceTime(2.0), 1.5, 1e-9), "a stretched note maps half speed onto its source");
    check(near(edits->sourceTime(3.5), 2.5, 1e-9), "the gap joins one note's sung end to the next's start");
    check(near(edits->sourceTime(4.5), 3.5, 1e-9), "a moved note plays its own audio");
    check(near(edits->sourceTime(6.0), 5.0, 1e-9), "after the last note, time runs one to one again");
    check(edits->noteAt(2.9) == 0 && edits->noteAt(3.5) == -1 && edits->noteAt(4.0) == 1, "finds the note at a time");

    edits->regions[0] = {1.0, 2.0};
    edits->regionCount = 1;
    check(edits->regionContains(1.5) && !edits->regionContains(2.0), "region test is half-open");
}

void testKeptRegions() {
    auto edits = std::make_unique<EditSnapshot>();
    auto runs = [&](int64_t start, int64_t count) {
        std::vector<std::pair<int64_t, int64_t>> result;
        edits->forEachUnkept(start, count, 1000.0, [&](int64_t first, int64_t length) { result.push_back({first, length}); });
        return result;
    };
    using Runs = std::vector<std::pair<int64_t, int64_t>>;
    check(runs(0, 512) == Runs{{0, 512}}, "with nothing kept, everything is recorded");
    check(!edits->isKept(0.1), "and nowhere is kept");

    edits->kept[0] = {1.0, 2.0};
    edits->kept[1] = {2.5, 3.0};
    edits->keptCount = 2;
    check(edits->isKept(1.0) && edits->isKept(1.999) && !edits->isKept(2.0) && !edits->isKept(0.999) && edits->isKept(2.75),
          "a kept stretch holds its start but not its end");
    check(runs(900, 200) == Runs{{900, 100}}, "recording stops where a kept stretch starts");
    check(runs(1200, 300).empty(), "nothing is recorded inside one");
    check(runs(1900, 200) == Runs{{2000, 100}}, "and carries on where it ends");
    check(runs(500, 3000) == Runs{{500, 500}, {2000, 500}, {3000, 500}}, "a block can span several");
    check(runs(3000, 100) == Runs{{3000, 100}}, "past the last one everything is recorded");
}

void testExchangeAndQueue() {
    auto exchange = std::make_unique<SnapshotExchange>();
    exchange->back().noteCount = 1;
    exchange->publish();
    exchange->back().noteCount = 2;
    exchange->publish();
    check(exchange->acquire().noteCount == 2, "the reader gets the newest published snapshot");
    check(exchange->acquire().noteCount == 2, "and keeps it until another is published");
    exchange->back().noteCount = 3;
    exchange->publish();
    check(exchange->acquire().noteCount == 3, "then picks up the next one");

    auto queue = std::make_unique<SpscQueue<int, 4>>();
    for (int i = 0; i < 4; ++i) {
        queue->push(i);
    }
    check(!queue->push(9), "a full queue refuses more");
    int value = -1;
    queue->pop(value);
    check(value == 0, "the queue is first in, first out");
}

void testNoteTracer() {
    auto queue = std::make_unique<NoteTracer::EventQueue>();
    NoteTracer tracer;
    tracer.setQueue(queue.get());
    NoteStateMachine machine;
    machine.reset();

    const double hop = 256.0 / kRate;
    auto step = [&](int i, bool voiced, int note, double pitch) {
        NoteActionList actions = machine.update(voiced, note, 0.0, 100, false);
        tracer.hop(true, i * hop, hop, actions, voiced ? pitch : 0.0);
    };
    int i = 0;
    for (; i < 3; ++i) step(i, false, -1, 0.0);
    for (; i < 23; ++i) step(i, true, 60, i % 2 ? 60.2 : 59.8);
    for (; i < 26; ++i) step(i, false, -1, 0.0);

    TraceEvent start, end, extra;
    bool gotStart = queue->pop(start);
    bool gotEnd = queue->pop(end);
    check(gotStart && start.kind == TraceEvent::NoteStart && start.value == 60, "traces a note start");
    check(near(start.time, 3 * hop, 1e-9), "moves the start back to the first voiced hop");
    check(gotEnd && end.kind == TraceEvent::NoteEnd && end.id == start.id, "traces the note end");
    check(near(end.time, 23 * hop, 1e-9), "ends the note where the voice stops");
    check(near(end.value, 60.0, 0.05), "reports the note's average sung pitch");
    check(!queue->pop(extra), "sends nothing else");
}

void testRendererPitchShift() {
    auto audio = std::make_unique<TimelineAudio>();
    recordTone(*audio, 57.0, 1.5);  // A3, 220 Hz
    PsolaRenderer renderer;
    renderer.prepare(kRate, 512);

    auto unchanged = singleNote(0.1, 1.4, 0.1, 1.4, 57.0, 57.0, 1.5);
    std::vector<float> dry = renderSpan(renderer, *audio, *unchanged, 1.5);
    check(near(detectHz(dry, 0.6), 220.0, 2.0), "an unedited note keeps its pitch");
    check(near(rms(dry, 0.4, 0.9), 0.32, 0.08), "and roughly its level");

    renderer.reset();
    auto raised = singleNote(0.1, 1.4, 0.1, 1.4, 59.0, 57.0, 1.5);
    std::vector<float> up = renderSpan(renderer, *audio, *raised, 1.5);
    check(near(detectHz(up, 0.6), midiToHz(59.0), 3.0), "moving a note up two semitones raises the audio to B3");

    renderer.reset();
    auto lowered = singleNote(0.1, 1.4, 0.1, 1.4, 52.0, 57.0, 1.5);
    std::vector<float> down = renderSpan(renderer, *audio, *lowered, 1.5);
    check(near(detectHz(down, 0.6), midiToHz(52.0), 3.0), "moving a note down five semitones lowers it to E3");

    bool finite = true;
    for (float sample : up) finite = finite && std::isfinite(sample);
    check(finite, "the output is finite");
}

void testRendererCorrection() {
    auto audio = std::make_unique<TimelineAudio>();
    recordTone(*audio, 57.3, 1.5);  // sung 30 cents sharp
    PsolaRenderer renderer;
    renderer.prepare(kRate, 512);

    auto edits = singleNote(0.1, 1.4, 0.1, 1.4, 57.0, 57.3, 1.5);
    std::vector<float> natural = renderSpan(renderer, *audio, *edits, 1.5);
    check(near(detectHz(natural, 0.6), midiToHz(57.3), 1.5), "with no correction the sharp tuning is kept");

    renderer.reset();
    edits->notes[0].centerAmount = 1.0f;
    std::vector<float> corrected = renderSpan(renderer, *audio, *edits, 1.5);
    check(near(detectHz(corrected, 0.6), 220.0, 1.0), "full pitch-centre correction pulls it onto A3");
}

// How many cents a tone is from `hz`, by timing its cycles between two times.
double centsOff(const std::vector<float>& signal, double hz, double from, double to) {
    double first = 0.0, last = 0.0;
    int cycles = -1;
    for (size_t i = (size_t)(from * kRate); i < (size_t)(to * kRate); ++i) {
        if (signal[i - 1] < 0.0f && signal[i] >= 0.0f) {
            last = (double)i - signal[i] / (signal[i] - signal[i - 1]);
            if (++cycles == 0) first = last;
        }
    }
    return cycles > 0 ? 1200.0 * std::log2(cycles * kRate / (last - first) / hz) : 1200.0;
}

// Grains used to slip a fraction of a sample each, which put corrected notes
// up to 14 cents out of tune.
void testCorrectedTuning() {
    double playback = 0.0, live = 0.0;
    for (int note = 48; note <= 84; note += 3) {
        auto audio = std::make_unique<TimelineAudio>();
        recordTone(*audio, note + 0.3, 1.5);
        auto edits = singleNote(0.1, 1.4, 0.1, 1.4, note, note + 0.3, 1.5);
        edits->notes[0].centerAmount = 1.0f;
        PsolaRenderer renderer;
        renderer.prepare(kRate, 512);
        playback = std::max(playback, std::fabs(centsOff(renderSpan(renderer, *audio, *edits, 1.5), midiToHz(note), 0.3, 1.2)));

        std::vector<float> input((size_t)(1.5 * kRate)), output(input.size());
        for (size_t i = 0; i < input.size(); ++i) input[i] = audio->sampleAt((int64_t)i);
        LiveCorrector corrector;
        corrector.prepare(kRate, 64, false);
        LiveCorrector::Settings settings;
        settings.retuneMs = 0.0;
        settings.midiNote = note;
        corrector.setSettings(settings);
        for (size_t at = 0; at + 64 <= input.size(); at += 64) {
            corrector.process(&input[at], &output[at], 64, false);
        }
        live = std::max(live, std::fabs(centsOff(output, midiToHz(note), 0.5, 1.4)));
    }
    std::printf("     furthest from the note: %.2f cents played back, %.2f live\n", playback, live);
    check(playback < 1.0, "corrected notes play back in tune from C3 to C6");
    check(live < 1.0, "and so does Live mode");
}

// How alike the two least alike neighbouring cycles are between two times: 1
// is identical, and roughness brings it down.
double leastAlikeCycles(const std::vector<float>& out, double note, double from, double to) {
    const auto period = (int64_t)std::llround(kRate / midiToHz(note));
    double worst = 1.0;
    for (int64_t at = (int64_t)(from * kRate); at < (int64_t)(to * kRate); at += 240) {
        double best = 0.0;
        for (int64_t lag = period - 12; lag <= period + 12; ++lag) {
            double dot = 0.0, a = 0.0, b = 0.0;
            for (int64_t i = at; i < at + period; ++i) {
                dot += (double)out[(size_t)i] * out[(size_t)(i + lag)];
                a += (double)out[(size_t)i] * out[(size_t)i];
                b += (double)out[(size_t)(i + lag)] * out[(size_t)(i + lag)];
            }
            best = std::max(best, dot / std::sqrt(a * b + 1.0e-12));
        }
        worst = std::min(worst, best);
    }
    return worst;
}

// A vowel whose two strongest peaks per cycle are nearly equal, which used
// to make playback flip between them and sound rough.
void testRendererSmoothness() {
    const double seconds = 1.5, note = 50.3;
    const int64_t count = (int64_t)(seconds * kRate);
    std::vector<float> samples((size_t)count);
    double phase = 0.0;
    for (int64_t i = 0; i < count; ++i) {
        const double t = (double)i / kRate;
        phase += 2.0 * M_PI * midiToHz(note + 0.3 * std::sin(2.0 * M_PI * 5.5 * t)) / kRate;
        const double wobble = 0.02 * std::sin(2.0 * M_PI * 3.1 * t);
        samples[(size_t)i] = (float)((0.06 + wobble) * std::sin(phase) + 0.4 * std::sin(2.0 * phase) + 0.1 * std::sin(5.0 * phase));
    }
    auto audio = std::make_unique<TimelineAudio>();
    audio->loadAudio(0, samples.data(), count);
    for (int64_t hop = 0; hop * TimelineAudio::kHopSize < count; ++hop) {
        const double t = (double)(hop * TimelineAudio::kHopSize) / kRate;
        audio->writeCurve(hop, (float)(note + 0.3 * std::sin(2.0 * M_PI * 5.5 * t)));
    }
    auto edits = singleNote(0.0, seconds, 0.0, seconds, 50.0, note, seconds);
    edits->notes[0].centerAmount = 1.0f;
    edits->notes[0].driftAmount = 0.7f;
    edits->notes[0].vibratoAmount = 0.0f;
    PsolaRenderer renderer;
    renderer.prepare(kRate, 512);
    const std::vector<float> out = renderSpan(renderer, *audio, *edits, seconds);
    const double worst = leastAlikeCycles(out, 50.0, 0.2, 1.3);
    check(worst > 0.95, "corrected playback stays smooth on a vowel with two peaks per cycle");
}

// Low Latency used to follow the loudest sample of each cycle, which breath
// moves around, and sounded rough.
void testLowLatencySmoothness() {
    for (const double note : {45.3, 60.3, 72.3}) {
        const auto count = (size_t)(1.5 * kRate);
        std::vector<float> input(count), output(count);
        std::mt19937 random(3);
        std::normal_distribution<double> breath(0.0, 0.01);
        double phase = 0.0;
        for (size_t i = 0; i < count; ++i) {
            const double hz = midiToHz(note + 0.3 * std::sin(2.0 * M_PI * 5.5 * (double)i / kRate));
            phase += 2.0 * M_PI * hz / kRate;
            double sample = breath(random);
            for (int harmonic = 1; harmonic * hz < 6000.0; ++harmonic) {
                const auto formant = [&](double centre, double width) {
                    const double away = (harmonic * hz - centre) / width;
                    return 1.0 / (1.0 + away * away);
                };
                const double level = formant(750.0, 90.0) + 0.6 * formant(1200.0, 110.0) + 0.15 * formant(2700.0, 170.0);
                sample += 0.25 * level / (0.3 + 0.7 * std::sqrt(harmonic)) * std::sin(harmonic * phase + 0.05 * harmonic * harmonic);
            }
            input[i] = (float)sample;
        }
        LiveCorrector corrector;
        corrector.prepare(kRate, 512, true);
        LiveCorrector::Settings settings;
        settings.retuneMs = 0.0;
        settings.gateDb = -60.0;
        settings.midiNote = (int)note;
        corrector.setSettings(settings);
        for (size_t at = 0; at + 512 <= count; at += 512) {
            corrector.process(&input[at], &output[at], 512, false);
        }
        check(leastAlikeCycles(output, std::floor(note), 0.3, 1.3) > 0.95, "Low Latency stays smooth on a breathy vowel");
    }
}

// An "ee" whose second harmonic falls on its first formant used to be heard an
// octave high; a leap that really is an octave still has to be followed.
void testLiveOctaves() {
    const auto sing = [](double note, double wobble, size_t count, double& phase, std::vector<float>& out) {
        for (size_t i = 0; i < count; ++i) {
            const double hz = midiToHz(note + wobble * std::sin(2.0 * M_PI * 5.5 * (double)i / kRate));
            phase += 2.0 * M_PI * hz / kRate;
            double sample = 0.0;
            for (int harmonic = 1; harmonic * hz < 6000.0; ++harmonic) {
                const auto formant = [&](double centre, double width) {
                    const double away = (harmonic * hz - centre) / width;
                    return 1.0 / (1.0 + away * away);
                };
                sample += (formant(300.0, 60.0) + 0.25 * formant(2300.0, 120.0) + 0.15 * formant(3000.0, 150.0))
                    / (0.3 + 0.7 * std::sqrt(harmonic)) * std::sin(harmonic * phase + 0.05 * harmonic * harmonic);
            }
            out.push_back((float)(0.25 * sample));
        }
    };
    for (const bool lowLatency : {false, true}) {
        // The pitch heard after every 64 samples of `input`.
        const auto listen = [&](const std::vector<float>& input) {
            LiveCorrector corrector;
            corrector.prepare(kRate, 64, lowLatency);
            LiveCorrector::Settings settings;
            settings.gateDb = -60.0;
            corrector.setSettings(settings);
            std::vector<float> output(64);
            std::vector<double> heard;
            for (size_t at = 0; at + 64 <= input.size(); at += 64) {
                corrector.process(&input[at], output.data(), 64, false);
                heard.push_back(corrector.detectedPitch());
            }
            return heard;
        };
        const auto secondsIn = [](size_t block) { return (double)(block + 1) * 64.0 / kRate; };

        int wrong = 0;
        for (const double note : {48.3, 50.3, 52.3, 76.3, 79.3}) {
            double phase = 0.0;
            std::vector<float> held;
            sing(note, 0.3, (size_t)kRate, phase, held);
            const auto heard = listen(held);
            for (size_t i = 0; i < heard.size(); ++i) {
                wrong += secondsIn(i) > 0.1 && std::fabs(heard[i] - note) > 2.0 ? 1 : 0;
            }
        }
        check(wrong == 0, lowLatency ? "Low Latency hears an \"ee\" in its own octave" : "Live hears an \"ee\" in its own octave");

        double slowest = 0.0;
        for (const double to : {50.0, 62.0}) {
            double phase = 0.0;
            std::vector<float> leap;
            sing(112.0 - to, 0.0, (size_t)(0.5 * kRate), phase, leap);
            sing(to, 0.0, (size_t)(0.5 * kRate), phase, leap);
            const auto heard = listen(leap);
            for (size_t i = 0; i < heard.size(); ++i) {
                if (secondsIn(i) > 0.5 && std::fabs(heard[i] - to) > 2.0) {
                    slowest = std::max(slowest, secondsIn(i) - 0.5);
                }
            }
        }
        check(slowest < 0.05, "and follows a sung octave within 50 ms");
    }
}

// One long note that starts low and drifts used to come out as two.
void testDriftingNoteStaysWhole() {
    const auto notesOf = [](auto pitchAt) {
        std::vector<float> samples((size_t)(1.6 * kRate), 0.0f);
        double phase = 0.0;
        for (size_t i = (size_t)(0.2 * kRate); i < (size_t)(1.4 * kRate); ++i) {
            phase += 2.0 * M_PI * midiToHz(pitchAt((double)i / kRate - 0.2)) / kRate;
            samples[i] = (float)(0.3 * std::sin(phase) + 0.2 * std::sin(2.0 * phase));
        }
        OfflineTracer tracer;
        tracer.trace(samples.data(), (int64_t)samples.size(), kRate, 0, TraceOptions{});
        std::vector<TraceEvent> events;
        for (int32_t i = 0; i < tracer.eventCount(); ++i) {
            events.push_back(tracer.eventAt(i));
        }
        return synthvocal::notesIn(events);
    };
    const auto drifting = notesOf([](double t) { return 59.7 + 0.4 * (t / 1.2 - 0.5) - 0.8 * std::max(0.0, 1.0 - t / 0.05); });
    check(drifting.size() == 1 && std::lround(drifting[0].pitch) == 60, "a long note that drifts is traced as one note");
    // Rests, moves, and rests again.
    const auto sagging = notesOf([](double t) { return 60.2 - 0.65 * std::clamp((t - 0.4) / 0.3, 0.0, 1.0); });
    check(sagging.size() == 1, "and so is one that settles a little lower");
    const auto stepping = notesOf([](double t) { return 60.2 - std::clamp((t - 0.4) / 0.04, 0.0, 1.0); });
    check(stepping.size() == 2, "but a semitone down is a new note");
}

// Slides into and out of notes used to come out as short notes of their own.
void testSlidesArentNotes() {
    struct Sung { double start, end, pitch, scoop, fall; };
    const std::vector<Sung> sung = {{0.2, 0.8, 60.0, 3.0, 0.0}, {0.9, 1.5, 64.0, 2.0, 4.0}, {1.6, 1.75, 62.0, 0.0, 0.0},
                                    {1.75, 2.4, 65.0, 0.0, 3.0}};
    const double slide = 0.14;
    std::vector<float> samples((size_t)(2.6 * kRate), 0.0f);
    double phase = 0.0;
    for (const Sung& note : sung) {
        for (auto i = (size_t)(note.start * kRate); i < (size_t)(note.end * kRate); ++i) {
            const double t = (double)i / kRate;
            const double pitch = note.pitch - note.scoop * std::max(0.0, 1.0 - (t - note.start) / slide)
                - note.fall * std::max(0.0, 1.0 - (note.end - t) / slide);
            phase += 2.0 * M_PI * midiToHz(pitch) / kRate;
            samples[i] = (float)(0.3 * std::sin(phase) + 0.2 * std::sin(2.0 * phase));
        }
    }
    OfflineTracer tracer;
    tracer.trace(samples.data(), (int64_t)samples.size(), kRate, 0, TraceOptions{});
    std::vector<TraceEvent> events;
    for (int32_t i = 0; i < tracer.eventCount(); ++i) {
        events.push_back(tracer.eventAt(i));
    }
    const auto notes = synthvocal::notesIn(events);
    bool right = notes.size() == sung.size();
    for (size_t i = 0; right && i < sung.size(); ++i) {
        right = std::lround(notes[i].pitch) == std::lround(sung[i].pitch) && near(notes[i].start, sung[i].start, 0.04);
    }
    check(right, "scoops and falls belong to their notes, and a quick held note still counts");
}

// Notes whose sound fits two octaves go where the singing around them is. A
// real octave leap, which only fits one, stays.
void testSettledOctaves() {
    struct Sung { double start, end, pitch, odd; };  // odd: level of the odd harmonics
    const auto found = [](const std::vector<Sung>& sung, double nearbyPitch) {
        std::vector<float> samples((size_t)((sung.back().end + 0.3) * kRate), 0.0f);
        for (const Sung& note : sung) {
            double phase = 0.0;
            for (auto i = (size_t)(note.start * kRate); i < (size_t)(note.end * kRate); ++i) {
                const double t = (double)i / kRate;
                phase += 2.0 * M_PI * midiToHz(note.pitch) / kRate;
                const double level = 0.2 * std::min({1.0, (t - note.start) / 0.02, (note.end - t) / 0.02});
                for (int h = 1; h <= 8; ++h) {
                    samples[i] += (float)(level * (h % 2 ? note.odd : 1.0) / h * std::sin(h * phase));
                }
            }
        }
        OfflineTracer tracer;
        TraceOptions options;
        options.nearbyPitch = nearbyPitch;
        tracer.trace(samples.data(), (int64_t)samples.size(), kRate, 0, options);
        std::vector<TraceEvent> events;
        for (int32_t i = 0; i < tracer.eventCount(); ++i) {
            events.push_back(tracer.eventAt(i));
        }
        std::vector<long> pitches;
        for (const synthvocal::FoundNote& note : synthvocal::notesIn(events)) {
            pitches.push_back(std::lround(note.pitch));
        }
        return pitches;
    };
    const std::vector<Sung> thin = {{0.2, 0.6, 57, 1.0}, {0.7, 1.1, 59, 1.0}, {1.2, 1.6, 60, 0.08}, {1.7, 2.1, 62, 1.0}, {2.2, 2.6, 59, 1.0}};
    check(found(thin, 0.0) == std::vector<long>{57, 59, 60, 62, 59}, "a thin note isn't heard an octave high");
    std::vector<Sung> leap = thin;
    leap[2] = {1.2, 1.6, 72, 1.0};
    check(found(leap, 0.0) == std::vector<long>{57, 59, 72, 62, 59}, "a real octave leap stays");
    const std::vector<Sung> alone = {{0.2, 0.8, 60, 0.08}};
    check(found(alone, 59.0) == std::vector<long>{60}, "a short take goes by the notes around it");
    check(found({{0.2, 0.8, 72, 1.0}}, 59.0) == std::vector<long>{72}, "unless it's clearly somewhere else");
}

// A quick legato run: 32 notes of 95 to 115 ms with 30 ms slides between them.
void testFastRuns() {
    const std::array<int, 16> steps = {60, 62, 64, 65, 67, 65, 64, 62, 60, 64, 67, 64, 69, 67, 62, 64};
    struct Sung { double start, pitch; };
    std::vector<Sung> sung;
    double end = 0.2;
    for (int i = 0; i < 32; ++i) {
        sung.push_back({end, (double)steps[(size_t)i % steps.size()]});
        end += 0.095 + 0.005 * (i % 5);
    }
    const double slide = 0.03;
    std::vector<float> samples((size_t)((end + 0.2) * kRate), 0.0f);
    double phase = 0.0;
    size_t note = 0;
    for (auto i = (size_t)(sung[0].start * kRate); i < (size_t)(end * kRate); ++i) {
        const double t = (double)i / kRate;
        while (note + 1 < sung.size() && t >= sung[note + 1].start - slide / 2.0) ++note;
        // Each slide is centred on the moment the next note starts.
        const double along = note > 0 ? std::clamp((t - sung[note].start) / slide + 0.5, 0.0, 1.0) : 1.0;
        const double from = note > 0 ? sung[note - 1].pitch : sung[0].pitch;
        phase += 2.0 * M_PI * midiToHz(from + (sung[note].pitch - from) * along) / kRate;
        samples[i] = (float)(0.3 * std::sin(phase) + 0.2 * std::sin(2.0 * phase));
    }
    OfflineTracer tracer;
    tracer.trace(samples.data(), (int64_t)samples.size(), kRate, 0, TraceOptions{});
    std::vector<TraceEvent> events;
    for (int32_t i = 0; i < tracer.eventCount(); ++i) {
        events.push_back(tracer.eventAt(i));
    }
    const auto found = synthvocal::notesIn(events);
    int right = 0;
    for (const Sung& wanted : sung) {
        right += std::any_of(found.begin(), found.end(), [&](const synthvocal::FoundNote& f) {
            return near(f.start, wanted.start, 0.04) && std::lround(f.pitch) == std::lround(wanted.pitch);
        });
    }
    std::printf("     fast run: %d of %d notes right, %d found\n", right, (int)sung.size(), (int)found.size());
    check(right >= 31 && found.size() <= sung.size(), "a fast legato run keeps its notes apart");
}

void testRendererTimeStretch() {
    auto audio = std::make_unique<TimelineAudio>();
    recordTone(*audio, 57.0, 1.0);
    PsolaRenderer renderer;
    renderer.prepare(kRate, 512);

    // The note sung from 0.1 s to 0.9 s now plays from 0.1 s to 1.7 s.
    auto stretched = singleNote(0.1, 0.9, 0.1, 1.7, 57.0, 57.0, 1.0);
    std::vector<float> out = renderSpan(renderer, *audio, *stretched, 2.0, 0.0f);
    check(rms(out, 1.3, 1.6) > 0.15, "a stretched note keeps sounding for its new length");
    check(near(detectHz(out, 1.2), 220.0, 2.0), "and keeps its pitch while stretched");
}

void testRendererPassThrough() {
    auto audio = std::make_unique<TimelineAudio>();
    recordTone(*audio, 57.0, 0.5);
    PsolaRenderer renderer;
    renderer.prepare(kRate, 512);
    auto edits = singleNote(0.1, 0.4, 0.1, 0.4, 57.0, 57.0, 0.5);
    std::vector<float> out = renderSpan(renderer, *audio, *edits, 1.0, 0.25f);
    check(near(out[(size_t)(0.8 * kRate)], 0.25f, 1e-6), "outside the recording, the live input passes through");
}

// Records a tone around `note` with `depth` semitones of 6 Hz vibrato and its curve.
void recordVibrato(TimelineAudio& audio, double note, double depth, double seconds) {
    const int64_t count = (int64_t)(seconds * kRate);
    std::vector<float> samples((size_t)count);
    double phase = 0.0;
    auto pitchAt = [&](int64_t i) { return note + depth * std::sin(2.0 * M_PI * 6.0 * (double)i / kRate); };
    for (int64_t i = 0; i < count; ++i) {
        phase += 2.0 * M_PI * midiToHz(pitchAt(i)) / kRate;
        samples[(size_t)i] = (float)(0.4 * std::sin(phase) + 0.2 * std::sin(2.0 * phase) + 0.1 * std::sin(3.0 * phase));
    }
    audio.loadAudio(0, samples.data(), count);
    for (int64_t hop = 0; hop * TimelineAudio::kHopSize < count; ++hop) {
        audio.writeCurve(hop, (float)pitchAt(hop * TimelineAudio::kHopSize));  // where the tracer centres each hop
    }
}

// How far the pitch swings, in semitones, measured every 10 ms over a span.
double pitchSwing(const std::vector<float>& signal, double from, double to) {
    double low = 1e9, high = -1e9;
    for (double t = from; t < to; t += 0.01) {
        double hz = detectHz(signal, t);
        if (hz > 0.0) {
            double note = 69.0 + 12.0 * std::log2(hz / 440.0);
            low = std::min(low, note);
            high = std::max(high, note);
        }
    }
    return high - low;
}

void testRendererVibratoAndTransition() {
    auto audio = std::make_unique<TimelineAudio>();
    recordVibrato(*audio, 57.0, 0.5, 1.5);  // A3 with ±50 cents at 6 Hz
    PsolaRenderer renderer;
    renderer.prepare(kRate, 512);

    auto edits = singleNote(0.1, 1.4, 0.1, 1.4, 57.0, 57.0, 1.5);
    std::vector<float> asSung = renderSpan(renderer, *audio, *edits, 1.5);
    const double sungSwing = pitchSwing(asSung, 0.4, 1.0);
    check(sungSwing > 0.5, "an unedited note keeps its vibrato");

    renderer.reset();
    edits->notes[0].driftAmount = 1.0f;
    std::vector<float> flattened = renderSpan(renderer, *audio, *edits, 1.5);
    check(pitchSwing(flattened, 0.4, 1.0) > 0.8 * sungSwing, "Drift 100% keeps the vibrato");

    renderer.reset();
    edits->notes[0].vibratoAmount = 0.0f;
    std::vector<float> still = renderSpan(renderer, *audio, *edits, 1.5);
    check(pitchSwing(still, 0.4, 1.0) < 0.25 * sungSwing, "Vibrato 0% takes the vibrato out");
    check(near(detectHz(still, 0.7), 220.0, 3.0), "and leaves the note on A3");

    renderer.reset();
    edits->notes[0].vibratoAmount = 2.0f;
    std::vector<float> wider = renderSpan(renderer, *audio, *edits, 1.5);
    check(pitchSwing(wider, 0.4, 1.0) > 1.5 * sungSwing, "Vibrato 200% widens it");

    // Two plain A3 notes back to back; the second is moved up to B3.
    auto flat = std::make_unique<TimelineAudio>();
    recordTone(*flat, 57.0, 1.5);
    auto pair = std::make_unique<EditSnapshot>();
    TracerNoteData first;
    first.sourceStart = first.start = 0.1;
    first.sourceEnd = first.end = 0.6;
    first.pitch = first.center = 57.0;
    TracerNoteData second = first;
    second.sourceStart = second.start = 0.6;
    second.sourceEnd = second.end = 1.4;
    second.pitch = 59.0;
    pair->notes[0] = first;
    pair->notes[1] = second;
    pair->noteCount = 2;
    pair->regions[0] = {0.0, 1.5};
    pair->regionCount = 1;

    renderer.reset();
    std::vector<float> quick = renderSpan(renderer, *flat, *pair, 1.5);
    check(near(detectHz(quick, 0.68), midiToHz(59.0), 4.0), "the default transition reaches B3 quickly");

    renderer.reset();
    pair->notes[1].transitionSeconds = 0.4f;
    std::vector<float> slide = renderSpan(renderer, *flat, *pair, 1.5);
    check(detectHz(slide, 0.68) < midiToHz(58.5), "a 400 ms transition is still sliding up 80 ms in");
    check(near(detectHz(slide, 1.15), midiToHz(59.0), 4.0), "and lands on B3 after it");
}

// Playback used to read the traced pitch about 4 ms late, so the sliding
// parts of a corrected note came out up to 12 cents off.
void testCorrectedSlides() {
    auto audio = std::make_unique<TimelineAudio>();
    recordVibrato(*audio, 57.0, 0.5, 1.5);
    PsolaRenderer renderer;
    renderer.prepare(kRate, 512);
    auto edits = singleNote(0.1, 1.4, 0.1, 1.4, 59.0, 57.0, 1.5);
    const std::vector<float> moved = renderSpan(renderer, *audio, *edits, 1.5);

    // Each cycle's pitch against what was sung at its middle, two semitones up.
    double worst = 0.0, last = 0.0;
    for (size_t i = (size_t)(0.3 * kRate); i < (size_t)(1.2 * kRate); ++i) {
        if (moved[i - 1] < 0.0f && moved[i] >= 0.0f) {
            const double crossing = (double)i - moved[i] / (moved[i] - moved[i - 1]);
            if (last > 0.0) {
                const double sung = 57.0 + 0.5 * std::sin(2.0 * M_PI * 6.0 * (crossing + last) / 2.0 / kRate);
                worst = std::max(worst, std::fabs(1200.0 * std::log2(kRate / (crossing - last) / midiToHz(sung + 2.0))));
            }
            last = crossing;
        }
    }
    std::printf("     furthest from the sung line, moved up: %.2f cents\n", worst);
    check(worst < 4.0, "a moved note keeps to the sung line while it slides");

    TimelineAudio jump;
    jump.ensureAllocated(0, 1024);
    jump.writeCurve(0, 57.0f);
    jump.writeCurve(1, 58.0f);
    jump.writeCurve(2, 64.0f);
    check(near(jump.pitchAt(128.0), 57.5, 1e-6), "the pitch between two hops is read between them");
    check(jump.pitchAt(384.0) == 58.0f, "but not across a jump to another note");
    check(jump.pitchAt(640.0) == 64.0f, "or into an unvoiced hop");
}

void testRendererDrawnCurve() {
    auto audio = std::make_unique<TimelineAudio>();
    recordTone(*audio, 57.0, 1.5);  // A3
    PsolaRenderer renderer;
    renderer.prepare(kRate, 512);

    auto edits = singleNote(0.1, 1.4, 0.1, 1.4, 57.0, 57.0, 1.5);
    edits->notes[0].drawnOffset = 0;
    edits->notes[0].drawnCount = 20;
    for (int i = 0; i < 20; ++i) edits->drawn[(size_t)i] = 2.0f;  // a flat line at B3
    std::vector<float> drawn = renderSpan(renderer, *audio, *edits, 1.5);
    check(near(detectHz(drawn, 0.7), midiToHz(59.0), 3.0), "drawing a flat line at B3 over a note sung at A3 plays B3");

    renderer.reset();
    for (int i = 0; i < 10; ++i) edits->drawn[(size_t)i] = kUndrawn;  // only the second half drawn
    std::vector<float> half = renderSpan(renderer, *audio, *edits, 1.5);
    check(near(detectHz(half, 0.3), 220.0, 3.0), "where nothing is drawn the note plays as edited");
    check(near(detectHz(half, 1.1), midiToHz(59.0), 3.0), "and the drawn part plays the drawing");

    renderer.reset();
    edits->notes[0].pitch = 55.0;  // moving the note moves its drawing
    std::vector<float> moved = renderSpan(renderer, *audio, *edits, 1.5);
    check(near(detectHz(moved, 1.1), 220.0, 3.0), "the drawing moves with the note");

    check(edits->drawnAt(edits->notes[0], 0.0) == kUndrawn && edits->drawnAt(edits->notes[0], 1.0) == 2.0f,
          "drawnAt reads the right ends of the curve");
}

void testQuantize() {
    const double sixteenth = quantizeGridSeconds(120.0, 16);
    check(near(sixteenth, 0.125, 1e-12), "a sixteenth at 120 BPM is 125 ms");
    check(near(quantizeGridSeconds(90.0, 4), 60.0 / 90.0, 1e-12), "a quarter note is one beat");

    const double starts[] = {0.04, 0.53, 1.19, 2.0, 3.311};
    bool onGrid = true, endsKept = true;
    for (double start : starts) {
        QuantizedSpan span = quantizeSpan(start, start + 0.4, sixteenth, 1.0, false, 0.03);
        double steps = span.start / sixteenth;
        onGrid = onGrid && near(steps, std::round(steps), 1e-9);
        endsKept = endsKept && near(span.end, start + 0.4, 1e-12);
    }
    check(onGrid, "at 100% every quantized start lands on the grid");
    check(endsKept, "and the ends stay put, stretching the notes");

    QuantizedSpan half = quantizeSpan(0.53, 0.9, sixteenth, 0.5, false, 0.03);
    check(near(half.start, 0.515, 1e-9), "at 50% a start moves half way to the grid line");

    QuantizedSpan kept = quantizeSpan(0.53, 0.9, sixteenth, 1.0, true, 0.03);
    check(near(kept.start, 0.5, 1e-9) && near(kept.end - kept.start, 0.37, 1e-9), "keep length moves the end too");

    QuantizedSpan tiny = quantizeSpan(0.11, 0.115, sixteenth, 1.0, false, 0.03);
    check(tiny.end - tiny.start >= 0.03 - 1e-12, "a note moved past its own end keeps the minimum length");
    check(quantizeSpan(0.5, 0.9, sixteenth, 0.0, false, 0.03).start == 0.5, "at 0% nothing moves");
}

void testResample() {
    // One second of A3 recorded at 44.1 kHz, starting at sample 4410 (0.1 s).
    const double from = 44100.0, to = kRate;
    const int64_t count = 44100, start = 4410;
    std::vector<float> input((size_t)count);
    for (int64_t i = 0; i < count; ++i) {
        input[(size_t)i] = (float)(0.5 * std::sin(2.0 * M_PI * 220.0 * (double)i / from));
    }
    const int64_t outStart = std::llround((double)start * to / from);
    const int64_t outCount = std::llround((double)count * to / from);
    check(outStart == 4800 && outCount == 48000, "a take keeps its start time and length at the new rate");

    std::vector<float> output((size_t)outCount);
    resample::audio(input.data(), count, start, from, to, output.data(), outStart, outCount);
    check(near(detectHz(output, 0.5), 220.0, 0.5), "a tone recorded at 44.1 kHz keeps its pitch at 48 kHz");
    check(near(rms(output, 0.2, 0.8), 0.5 / std::sqrt(2.0), 0.01), "and its level");

    std::vector<float> down((size_t)count);
    resample::audio(output.data(), outCount, outStart, to, from, down.data(), start, count);
    double error = 0.0;
    for (int64_t i = 2000; i < count - 2000; ++i) {
        error = std::max(error, (double)std::fabs(down[(size_t)i] - input[(size_t)i]));
    }
    check(error < 0.01, "converting back to 44.1 kHz returns the original samples");

    // A curve of 0 (unvoiced) then A3: the switch keeps its time.
    const int hop = TimelineAudio::kHopSize;
    std::vector<float> curve(100);
    for (int i = 0; i < 100; ++i) curve[(size_t)i] = i < 50 ? 0.0f : 57.0f;
    const int64_t outHops = 110;
    std::vector<float> curveOut((size_t)outHops);
    resample::curve(curve.data(), 100, 0, from, to, hop, curveOut.data(), 0, outHops);
    int switchHop = -1;
    for (int i = 0; i < outHops; ++i) {
        if (curveOut[(size_t)i] > 0.0f) { switchHop = i; break; }
    }
    const double switchSeconds = 50.0 * hop / from;
    check(std::fabs(switchHop * hop / to - switchSeconds) <= (double)hop / to, "the pitch curve keeps its timing");
    check(curveOut[105] == 57.0f, "and its values");
}

void testScale() {
    using namespace scale;
    check(pitchClassMask(0, Major, 0) == 0b101010110101, "C major allows C D E F G A B");
    check(pitchClassMask(2, Major, 0) == 0b101011010110, "D major allows C# and F#, not C or F");
    check(pitchClassMask(9, Minor, 0) == pitchClassMask(0, Major, 0), "A minor has the notes of C major");
    check(pitchClassMask(5, Custom, 0b1001) == 0b1001, "a custom scale ignores the key");

    const uint16_t cMajor = pitchClassMask(0, Major, 0);
    check(nearestNote(60.3, kAllNotes) == 60.0, "chromatic snaps to the nearest semitone");
    check(nearestNote(61.2, cMajor) == 62.0, "C#+20 cents snaps up to D in C major");
    check(nearestNote(61.0, cMajor) == 60.0, "a tie between two scale notes goes to the lower one");
    check(nearestNote(66.4, pitchClassMask(0, MajorPentatonic, 0)) == 67.0, "pentatonic skips F, so F# goes to G");
    check(nearestNote(61.3, 0) == 61.3, "an empty custom scale leaves the pitch alone");
}

// Feeds a harmonic tone through a LiveCorrector in 256-sample blocks.
std::vector<float> correctTone(LiveCorrector& corrector, double note, double seconds) {
    const auto count = (size_t)(seconds * kRate);
    std::vector<float> input(count), output(count, 0.0f);
    const double hz = midiToHz(note);
    for (size_t i = 0; i < count; ++i) {
        double phase = 2.0 * M_PI * hz * (double)i / kRate;
        input[i] = (float)(0.4 * std::sin(phase) + 0.2 * std::sin(2.0 * phase) + 0.1 * std::sin(3.0 * phase));
    }
    for (size_t at = 0; at < count; at += 256) {
        int frames = (int)std::min<size_t>(256, count - at);
        corrector.process(input.data() + at, output.data() + at, frames, false);
    }
    return output;
}

double cents(double hz, double note) { return 1200.0 * std::log2(hz / midiToHz(note)); }

void testLiveCorrection() {
    LiveCorrector corrector;
    corrector.prepare(kRate, 512, false);
    check(corrector.latencySamples() == 1536, "live correction reports 1536 samples of latency");

    LiveCorrector::Settings instant;
    instant.retuneMs = 0.0;
    corrector.setSettings(instant);
    std::vector<float> out = correctTone(corrector, 57.3, 1.0);
    check(std::fabs(cents(detectHz(out, 0.6), 57.0)) < 5.0, "a note 30 cents sharp comes out on A3 at instant retune");
    check(near(rms(out, 0.5, 0.9), 0.324, 0.06), "and at the level it was sung");
    check(near(corrector.detectedPitch(), 57.3, 0.05) && corrector.targetNote() == 57.0, "the meters show the sung and target notes");

    LiveCorrector::Settings inKey = instant;
    inKey.scaleMask = scale::pitchClassMask(0, scale::Major, 0);
    corrector.setSettings(inKey);
    corrector.reset();
    out = correctTone(corrector, 61.2, 1.0);
    check(std::fabs(cents(detectHz(out, 0.6), 62.0)) < 5.0, "a note outside C major snaps to the nearest scale note");

    LiveCorrector::Settings slow;
    slow.retuneMs = 400.0;
    corrector.setSettings(slow);
    corrector.reset();
    out = correctTone(corrector, 57.3, 1.5);
    check(cents(detectHz(out, 0.1), 57.0) > 15.0, "a slow retune leaves the start of a note mostly as sung");
    check(std::fabs(cents(detectHz(out, 1.4), 57.0)) < 8.0, "and has pulled it in tune a second later");

    LiveCorrector::Settings humanized = slow;
    humanized.retuneMs = 0.0;
    humanized.humanize = 1.0;
    corrector.setSettings(humanized);
    corrector.reset();
    out = correctTone(corrector, 57.3, 1.0);
    check(std::fabs(cents(detectHz(out, 0.08), 57.0)) < 8.0, "humanize keeps the start of a note fast");

    LiveCorrector::Settings formant = instant;
    formant.formantSemitones = 4.0;
    corrector.setSettings(formant);
    corrector.reset();
    out = correctTone(corrector, 57.0, 1.0);
    check(std::fabs(cents(detectHz(out, 0.6), 57.0)) < 8.0, "moving the formants keeps the pitch");
}

// Spectral centroid (Hz) of 4096 samples from `atSeconds`, by a plain DFT up to 4 kHz.
double spectralCentroid(const std::vector<float>& signal, double atSeconds) {
    const size_t n = 4096, start = (size_t)(atSeconds * kRate);
    double weighted = 0.0, total = 0.0;
    for (int bin = 1; bin * kRate / (double)n < 4000.0; ++bin) {
        double re = 0.0, im = 0.0;
        for (size_t i = 0; i < n; ++i) {
            double window = 0.5 - 0.5 * std::cos(2.0 * M_PI * (double)i / (double)n);
            double angle = 2.0 * M_PI * bin * (double)i / (double)n;
            re += signal[start + i] * window * std::cos(angle);
            im -= signal[start + i] * window * std::sin(angle);
        }
        double magnitude = std::sqrt(re * re + im * im);
        weighted += magnitude * bin * kRate / (double)n;
        total += magnitude;
    }
    return total > 0.0 ? weighted / total : 0.0;
}

void testLiveFormantCharacter() {
    double centroids[3];
    const double formants[3] = {-4.0, 0.0, 4.0};
    for (int k = 0; k < 3; ++k) {
        LiveCorrector corrector;
        corrector.prepare(kRate, 512, false);
        LiveCorrector::Settings settings;
        settings.retuneMs = 0.0;
        settings.formantSemitones = formants[k];
        corrector.setSettings(settings);
        std::vector<float> out = correctTone(corrector, 57.0, 1.0);
        centroids[k] = spectralCentroid(out, 0.5);
        check(std::fabs(cents(detectHz(out, 0.6), 57.0)) < 8.0, "a formant (throat) change keeps the pitch");
    }
    check(centroids[0] < centroids[1] - 20.0, "a longer throat (formant down) darkens the voice");
    check(centroids[2] > centroids[1] + 20.0, "a shorter throat (formant up) brightens it");
}

// A steady vowel without breath.
std::vector<float> vowel(double note, double seconds) {
    std::vector<float> samples((size_t)(seconds * kRate));
    double phase = 0.0;
    for (size_t i = 0; i < samples.size(); ++i) {
        const double hz = midiToHz(note);
        phase += 2.0 * M_PI * hz / kRate;
        for (int harmonic = 1; harmonic * hz < 6000.0; ++harmonic) {
            const auto formant = [&](double centre, double width) {
                const double away = (harmonic * hz - centre) / width;
                return 1.0 / (1.0 + away * away);
            };
            const double level = formant(500.0, 90.0) + 0.5 * formant(1200.0, 110.0) + 0.15 * formant(2700.0, 170.0);
            samples[i] += (float)(0.4 * level / std::sqrt(harmonic) * std::sin(harmonic * phase + 0.05 * harmonic * harmonic));
        }
    }
    return samples;
}

// Moving a voice moves its harmonics on and off the vowel's peaks. It should
// stay as loud as it was sung.
void testLevelWhenMoved() {
    const auto decibels = [](double a, double b) { return 20.0 * std::log10(a / b); };
    for (const double note : {47.0, 59.0, 71.0}) {
        const std::vector<float> sung = vowel(note, 1.5);
        auto audio = std::make_unique<TimelineAudio>();
        audio->loadAudio(0, sung.data(), (int64_t)sung.size());
        for (int64_t hop = 0; hop * TimelineAudio::kHopSize < (int64_t)sung.size(); ++hop) {
            audio->writeCurve(hop, (float)note);
        }
        const double level = rms(sung, 0.5, 1.0);
        for (const double formant : {-3.0, 0.0, 3.0}) {
            for (const double shift : {-5.0, -1.0, 0.0, 1.0, 5.0}) {
                PsolaRenderer renderer;
                renderer.prepare(kRate, 512);
                auto edits = singleNote(0.1, 1.4, 0.1, 1.4, note + shift, note, 1.5);
                edits->notes[0].formantSemitones = (float)formant;
                const double moved = decibels(rms(renderSpan(renderer, *audio, *edits, 1.5), 0.5, 1.0), level);
                char what[96];
                std::snprintf(what, sizeof what, "a note at %.0f moved %+.0f, formant %+.0f, stays as loud (%+.2f dB)", note, shift, formant, moved);
                check(std::fabs(moved) < 0.5, what);
            }
            for (const bool lowLatency : {false, true}) {
                LiveCorrector corrector;
                corrector.prepare(kRate, 512, lowLatency);
                LiveCorrector::Settings settings;
                settings.retuneMs = 0.0;
                settings.formantSemitones = formant;
                settings.midiNote = (int)note + 5;
                corrector.setSettings(settings);
                std::vector<float> out(sung.size());
                for (size_t at = 0; at + 512 <= sung.size(); at += 512) {
                    corrector.process(&sung[at], &out[at], 512, false);
                }
                const double moved = decibels(rms(out, 0.5, 1.0), level);
                char what[112];
                std::snprintf(what, sizeof what, "live%s, a note at %.0f moved up 5, formant %+.0f, stays as loud (%+.2f dB)",
                              lowLatency ? " with low latency" : "", note, formant, moved);
                check(std::fabs(moved) < 0.5, what);
            }
        }
    }
}

void testLiveAutoKey() {
    LiveCorrector corrector;
    corrector.prepare(kRate, 512, false);
    LiveCorrector::Settings settings;
    settings.retuneMs = 0.0;
    settings.autoKey = true;
    corrector.setSettings(settings);

    std::vector<float> out = correctTone(corrector, 61.3, 0.5);
    check(corrector.autoKey() == -1, "with too little singing there's no key yet");
    check(std::fabs(cents(detectHz(out, 0.3), 61.0)) < 8.0, "so it snaps to the nearest semitone");

    // A tune in G major, leaning on G, B and D.
    const double tune[] = {67, 71, 74, 72, 71, 69, 67, 66, 67, 74, 71, 67, 64, 66, 67, 62};
    for (double note : tune) {
        correctTone(corrector, note, 0.5);
    }
    check(corrector.autoKey() == 7, "after a few seconds of a tune in G major it settles on G major");
    out = correctTone(corrector, 65.3, 1.0);  // F, outside G major
    check(std::fabs(cents(detectHz(out, 0.6), 66.0)) < 8.0, "and an F then snaps to F# in that key");
}

void testLiveLatency() {
    for (bool lowLatency : {false, true}) {
        LiveCorrector corrector;
        corrector.prepare(kRate, 512, lowLatency);
        std::vector<float> input(4096, 0.0f), output(4096, 0.0f);
        input[100] = 1.0f;
        for (size_t at = 0; at < input.size(); at += 256) {
            corrector.process(input.data() + at, output.data() + at, 256, true);
        }
        const size_t expected = 100 + (size_t)corrector.latencySamples();
        check(output[expected] == 1.0f, lowLatency ? "bypass delays by the low-latency amount (240 samples)"
                                                   : "bypass delays the input by exactly the reported latency");
    }
    LiveCorrector fast;
    fast.prepare(kRate, 512, true);
    check(fast.latencySamples() == 240, "low latency runs 5 ms behind");
    LiveCorrector::Settings instant;
    instant.retuneMs = 0.0;
    fast.setSettings(instant);
    std::vector<float> out = correctTone(fast, 69.3, 1.0);
    check(std::fabs(cents(detectHz(out, 0.6), 69.0)) < 5.0, "low-latency mode corrects A4 too");

    for (double note : {40.0, 45.0, 52.0, 64.0, 81.0}) {  // E2 (82 Hz) to A5
        fast.reset();
        out = correctTone(fast, note + 0.3, 1.0);
        char what[80];
        std::snprintf(what, sizeof what, "low latency corrects %.0f Hz, at the level it was sung", midiToHz(note));
        check(std::fabs(cents(detectHz(out, 0.6), note)) < 5.0 && near(rms(out, 0.5, 0.9), 0.324, 0.06), what);
    }

    LiveCorrector::Settings formant = instant;
    for (double semitones : {-9.0, 9.0}) {
        formant.formantSemitones = semitones;
        fast.setSettings(formant);
        fast.reset();
        out = correctTone(fast, 57.3, 1.0);
        check(std::fabs(cents(detectHz(out, 0.6), 57.0)) < 8.0, "and stays in tune with the formants moved");
    }
}

// The low-latency output can't depend on how the host slices the audio, and a
// note starting, jumping and stopping mustn't click.
void testLiveStreaming() {
    std::vector<float> input((size_t)(1.2 * kRate), 0.0f);
    double phase = 0.0;
    for (size_t i = 0; i < input.size(); ++i) {
        const double t = (double)i / kRate;
        phase += 2.0 * M_PI * midiToHz(t < 0.6 ? 45.3 : 64.3) / kRate;
        const double level = std::clamp(std::min(t - 0.1, 1.1 - t) / 0.02, 0.0, 1.0);
        input[i] = (float)(level * (0.4 * std::sin(phase) + 0.2 * std::sin(2.0 * phase)));
    }
    std::vector<float> outputs[2];
    for (int k = 0; k < 2; ++k) {
        LiveCorrector corrector;
        corrector.prepare(kRate, 512, true);
        LiveCorrector::Settings instant;
        instant.retuneMs = 0.0;
        corrector.setSettings(instant);
        outputs[k].assign(input.size(), 0.0f);
        const size_t block = k == 0 ? 37 : 512;
        for (size_t at = 0; at < input.size(); at += block) {
            corrector.process(input.data() + at, outputs[k].data() + at, (int)std::min(block, input.size() - at), false);
        }
    }
    check(outputs[0] == outputs[1], "low latency sounds the same at any buffer size");
    float step = 0.0f, sungStep = 0.0f;
    for (size_t i = 1; i < input.size(); ++i) {
        step = std::max(step, std::fabs(outputs[0][i] - outputs[0][i - 1]));
        sungStep = std::max(sungStep, std::fabs(input[i] - input[i - 1]));
    }
    check(step < 1.5f * sungStep, "and a note starting, jumping two octaves or stopping doesn't click");
}

void testMidiTarget() {
    HeldNotes held;
    check(held.current() == -1, "with no keys held there's no MIDI target");
    held.handleMidi(0x90, 52, 100);  // E3 on
    held.handleMidi(0x91, 60, 90);   // C4 on, channel 2
    check(held.current() == 60, "the newest key held wins");
    held.handleMidi(0x91, 60, 0);    // note on at velocity 0 is a release
    check(held.current() == 52, "releasing it falls back to the key still held");
    held.handleMidi(0x90, 55, 80);
    held.handleMidi(0x80, 52, 0);
    check(held.current() == 55, "releasing an older key keeps the newest");
    held.handleMidi(0xB0, 123, 0);
    check(held.current() == -1, "all notes off clears the held keys");
    for (int note = 30; note < 50; ++note) {
        held.noteOn(note);
    }
    check(held.current() == 49, "holding more keys than it tracks still follows the newest");

    LiveCorrector corrector;
    corrector.prepare(kRate, 512, false);
    LiveCorrector::Settings settings;
    settings.retuneMs = 0.0;
    settings.midiNote = 52;  // E3
    corrector.setSettings(settings);
    std::vector<float> out = correctTone(corrector, 57.0, 1.0);
    check(std::fabs(cents(detectHz(out, 0.6), 52.0)) < 8.0, "holding E3 while A3 is sung makes the output E3");
    check(corrector.targetNote() == 52.0, "and the meter shows E3 as the target");

    settings.midiNote = -1;
    settings.passThrough = true;
    corrector.setSettings(settings);
    corrector.reset();
    out = correctTone(corrector, 57.3, 1.0);
    check(std::fabs(cents(detectHz(out, 0.6), 57.3)) < 8.0, "with Pass Through and no key held, the pitch stays as sung");

    settings.passThrough = false;
    corrector.setSettings(settings);
    corrector.reset();
    out = correctTone(corrector, 57.3, 1.0);
    check(std::fabs(cents(detectHz(out, 0.6), 57.0)) < 5.0, "otherwise it falls back to the scale");
}

void testOfflineTracer() {
    // A3 for 0.5 s, 0.2 s of silence, then C4 for 0.5 s, imported at 2 s.
    std::vector<float> samples((size_t)(1.2 * kRate), 0.0f);
    auto tone = [&](double note, double from, double to) {
        const double hz = midiToHz(note);
        for (auto i = (size_t)(from * kRate); i < (size_t)(to * kRate); ++i) {
            double phase = 2.0 * M_PI * hz * (double)i / kRate;
            samples[i] = (float)(0.4 * std::sin(phase) + 0.2 * std::sin(2.0 * phase));
        }
    };
    tone(57.0, 0.0, 0.5);
    tone(60.0, 0.7, 1.2);

    OfflineTracer tracer;
    const int64_t start = (int64_t)(2.0 * kRate);
    tracer.trace(samples.data(), (int64_t)samples.size(), kRate, start, TraceOptions{});

    std::vector<TraceEvent> events;
    for (int32_t i = 0; i < tracer.eventCount(); ++i) {
        events.push_back(tracer.eventAt(i));
    }
    check(events.size() == 6, "an imported take traces a segment and two notes");
    if (events.size() == 6) {
        check(events[0].kind == TraceEvent::SegmentStart && near(events[0].time, 2.0, 1e-9), "the segment starts where the file was placed");
        check(events[1].kind == TraceEvent::NoteStart && near(events[1].time, 2.0, 0.03), "the first note starts with the file");
        check(events[2].kind == TraceEvent::NoteEnd && near(events[2].value, 57.0, 0.05) && near(events[2].time, 2.5, 0.03), "and is an A3 ending at 2.5 s");
        check(events[3].kind == TraceEvent::NoteStart && near(events[3].time, 2.7, 0.03), "the second note starts at 2.7 s");
        check(events[4].kind == TraceEvent::NoteEnd && near(events[4].value, 60.0, 0.05), "and is a C4");
        check(events[5].kind == TraceEvent::SegmentEnd && near(events[5].time, 3.2, 1e-9), "the segment ends with the file");
        check(events[1].id >= OfflineTracer::kFirstNoteId, "imported note ids can't meet live ones");
    }
    const int64_t midHop = (int64_t)(2.25 * kRate) / TimelineAudio::kHopSize - tracer.firstHop();
    check(midHop >= 0 && midHop < tracer.curveCount() && near(tracer.curveAt(midHop), 57.0, 0.05), "the pitch curve is filled in");
    const int64_t gapHop = (int64_t)(2.6 * kRate) / TimelineAudio::kHopSize - tracer.firstHop();
    check(tracer.curveAt(gapHop) == 0.0f, "and is unvoiced in the silence");
}

// Sung phrases with known notes (SyntheticVocal.hpp): scoops, vibrato,
// repeated notes, breaths and "s", a weak fundamental, low and high voices
// and a noisy room. The hop-by-hop tracer this replaced scored F1 0.44 here.
void testNoteRecognition() {
    for (double rate : {44100.0, 48000.0, 96000.0}) {
        synthvocal::Score total;
        int octaveErrors = 0;
        for (const synthvocal::Phrase& phrase : synthvocal::phrases()) {
            const std::vector<float> audio = synthvocal::render(phrase, rate);
            OfflineTracer tracer;
            tracer.trace(audio.data(), (int64_t)audio.size(), rate, 0, TraceOptions{});
            std::vector<TraceEvent> events;
            for (int32_t i = 0; i < tracer.eventCount(); ++i) {
                events.push_back(tracer.eventAt(i));
            }
            const synthvocal::Score score = synthvocal::score(phrase, synthvocal::notesIn(events));
            total.expected += score.expected;
            total.found += score.found;
            total.correct += score.correct;
            octaveErrors += score.octaveErrors;
            if (rate == 48000.0) {
                std::printf("     %-32s %d of %d notes right, %d found\n", phrase.name, score.correct, score.expected, score.found);
            }
        }
        std::printf("     at %.0f Hz: precision %.2f, recall %.2f, F1 %.2f\n", rate, total.precision(), total.recall(), total.f1());
        check(total.f1() >= 0.95, "sung phrases trace to their notes (F1 at least 0.95)");
        check(octaveErrors == 0, "with no octave errors");
    }
}

void testKeyDetection() {
    // Each scale note sung for the same time.
    double cMajor[12] = {1, 0, 1, 0, 1, 1, 0, 1, 0, 1, 0, 1};
    keydetect::Key key = keydetect::detect(cMajor);
    check(key.tonic == 0 && !key.minor, "the notes of C major detect C major");

    // A natural minor with A sung longest, as a melody resting on its tonic.
    double aMinor[12] = {1, 0, 1, 0, 1.5, 1, 0, 1, 0, 3, 0, 1};
    key = keydetect::detect(aMinor);
    check(key.tonic == 9 && key.minor, "A minor with a weighted A detects A minor");

    double gMajor[12] = {1, 0, 1, 0, 1, 0, 1, 2, 0, 1, 0, 1};
    key = keydetect::detect(gMajor);
    check(key.tonic == 7 && !key.minor, "G major with G sung longest detects G major");

    double silence[12] = {};
    check(keydetect::detect(silence).tonic == -1, "with no notes there is no key");
}

void testImportOptions() {
    // Two notes 0.1 s apart.
    std::vector<float> samples((size_t)(1.1 * kRate), 0.0f);
    auto tone = [&](double note, double from, double to, double level) {
        const double hz = midiToHz(note);
        for (auto i = (size_t)(from * kRate); i < (size_t)(to * kRate); ++i) {
            samples[i] += (float)(level * std::sin(2.0 * M_PI * hz * (double)i / kRate));
        }
    };
    tone(57.0, 0.0, 0.5, 0.4);
    tone(60.0, 0.6, 1.1, 0.4);

    auto noteEvents = [](const OfflineTracer& tracer, TraceEvent::Kind kind) {
        std::vector<TraceEvent> found;
        for (int32_t i = 0; i < tracer.eventCount(); ++i) {
            if (tracer.eventAt(i).kind == kind) {
                found.push_back(tracer.eventAt(i));
            }
        }
        return found;
    };

    OfflineTracer tracer;
    tracer.trace(samples.data(), (int64_t)samples.size(), kRate, 0, TraceOptions{});
    auto ends = noteEvents(tracer, TraceEvent::NoteEnd);
    auto starts = noteEvents(tracer, TraceEvent::NoteStart);
    check(ends.size() == 2 && starts.size() == 2 && starts[1].time - ends[0].time > 0.05, "without legato the notes keep their gap");

    TraceOptions legato;
    legato.legatoSeconds = 0.2;
    tracer.trace(samples.data(), (int64_t)samples.size(), kRate, 0, legato);
    ends = noteEvents(tracer, TraceEvent::NoteEnd);
    starts = noteEvents(tracer, TraceEvent::NoteStart);
    check(ends.size() == 2 && starts.size() == 2 && ends[0].time == starts[1].time, "legato joins a note to the next one");
    check(ends.size() == 2 && near(ends[1].time, 1.1, 0.03), "and leaves the last note's end alone");

    // A loud hum under a quiet A3: the low cut lets the detector hear the voice.
    std::vector<float> humming((size_t)(0.6 * kRate), 0.0f);
    for (size_t i = 0; i < humming.size(); ++i) {
        const double t = (double)i / kRate;
        humming[i] = (float)(0.6 * std::sin(2.0 * M_PI * 60.0 * t) + 0.15 * std::sin(2.0 * M_PI * 220.0 * t));
    }
    TraceOptions cut;
    cut.lowCutHz = 160.0;
    tracer.trace(humming.data(), (int64_t)humming.size(), kRate, 0, cut);
    ends = noteEvents(tracer, TraceEvent::NoteEnd);
    check(ends.size() == 1 && near(ends[0].value, 57.0, 0.1), "a low cut removes hum before tracing");

    TraceOptions range;
    range.lowestNote = 58;
    tracer.trace(samples.data(), (int64_t)samples.size(), kRate, 0, range);
    starts = noteEvents(tracer, TraceEvent::NoteStart);
    check(starts.size() == 1 && starts[0].value == 60.0, "a note range leaves out the A3 below it");

    std::vector<float> blip((size_t)(0.6 * kRate), 0.0f);
    for (size_t i = 0; i < blip.size(); ++i) {
        const double t = (double)i / kRate;
        const bool on = t < 0.12 || (t > 0.2 && t < 0.6);
        blip[i] = on ? (float)(0.4 * std::sin(2.0 * M_PI * 220.0 * t)) : 0.0f;
    }
    TraceOptions longOnly;
    longOnly.minimumNoteSeconds = 0.2;
    tracer.trace(blip.data(), (int64_t)blip.size(), kRate, 0, longOnly);
    starts = noteEvents(tracer, TraceEvent::NoteStart);
    ends = noteEvents(tracer, TraceEvent::NoteEnd);
    check(starts.size() == 1 && ends.size() == 1 && starts[0].id == ends[0].id && starts[0].time > 0.15,
          "a minimum length drops the short note and keeps the long one");

    TraceOptions loudGate;
    loudGate.gateThresholdDb = -6.0f;
    tracer.trace(samples.data(), (int64_t)samples.size(), kRate, 0, loudGate);
    check(noteEvents(tracer, TraceEvent::NoteStart).empty(), "a gate above the vocal's level traces nothing");
}

// Min Length, Note Split and Join Gaps: how what was sung is cut into notes.
void testNoteDetectionParameters() {
    struct Sung { double start, end, pitch; };
    const auto trace = [](const std::vector<Sung>& sung, const TraceOptions& options) {
        std::vector<float> samples((size_t)((sung.back().end + 0.2) * kRate), 0.0f);
        double phase = 0.0;
        for (const Sung& note : sung) {
            for (auto i = (size_t)(note.start * kRate); i < (size_t)(note.end * kRate); ++i) {
                phase += 2.0 * M_PI * midiToHz(note.pitch) / kRate;
                samples[i] = (float)(0.3 * std::sin(phase) + 0.2 * std::sin(2.0 * phase));
            }
        }
        OfflineTracer tracer;
        tracer.trace(samples.data(), (int64_t)samples.size(), kRate, 0, options);
        std::vector<TraceEvent> events;
        for (int32_t i = 0; i < tracer.eventCount(); ++i) {
            events.push_back(tracer.eventAt(i));
        }
        return synthvocal::notesIn(events);
    };

    // A3, then a quick step up to B3 and back, with no gap.
    const std::vector<Sung> quick = {{0.2, 0.7, 57.0}, {0.7, 0.78, 59.0}, {0.78, 1.3, 57.0}};
    TraceOptions options;
    options.noteSplit = 1.0;
    check(trace(quick, options).size() == 3, "Note Split all the way up keeps a quick step as its own note");
    options.noteSplit = 0.0;
    check(trace(quick, options).size() == 1, "and all the way down leaves it in the note around it");

    // The same note twice, 80 ms apart, then another pitch 80 ms later.
    const std::vector<Sung> gaps = {{0.2, 0.6, 57.0}, {0.68, 1.1, 57.0}, {1.18, 1.6, 60.0}};
    options = TraceOptions{};
    check(trace(gaps, options).size() == 3, "with Join Gaps off, a repeated note is two notes");
    options.joinGapSeconds = 0.15;
    const auto joined = trace(gaps, options);
    check(joined.size() == 2 && near(joined[0].start, 0.2, 0.03) && near(joined[0].end, 1.1, 0.03)
          && std::lround(joined[1].pitch) == 60, "Join Gaps makes it one, and leaves the next pitch alone");
    options.joinGapSeconds = 0.03;
    check(trace(gaps, options).size() == 3, "a gap longer than Join Gaps stays");

    // Two 60 ms bits of one note, too short on their own for a 100 ms Min Length.
    const std::vector<Sung> bits = {{0.2, 0.27, 57.0}, {0.32, 0.39, 57.0}, {0.8, 1.3, 60.0}};
    options = TraceOptions{};
    options.minimumNoteSeconds = 0.1;
    check(trace(bits, options).size() == 1, "Min Length drops notes shorter than it");
    options.joinGapSeconds = 0.1;
    check(trace(bits, options).size() == 2, "and counts a joined note's whole length");
}

}  // namespace

void testNoteDetectionInput() {
    // A streaming filter, fed in hop-sized pieces, matches filtering the whole buffer.
    std::vector<float> signal(4096);
    for (size_t i = 0; i < signal.size(); ++i) signal[i] = (float)std::sin(0.05 * (double)i) + 0.3f * (float)std::sin(0.9 * (double)i);
    std::vector<float> whole = signal;
    Biquad::highPass(80.0, 48000.0).run(whole);
    Biquad streaming = Biquad::highPass(80.0, 48000.0);
    float worst = 0.0f;
    for (size_t i = 0; i < signal.size(); ++i) worst = std::max(worst, std::fabs(streaming.process(signal[i]) - whole[i]));
    check(worst < 1.0e-6f, "a streaming biquad matches the whole-buffer one");

    // A clear A3 passes inside the range and is ignored outside it.
    const double rate = 48000.0;
    YinPitchDetector detector;
    detector.prepare(rate, tracing::kWindowSize);
    std::vector<float> window(tracing::kWindowSize);
    for (int i = 0; i < tracing::kWindowSize; ++i) window[(size_t)i] = 0.5f * (float)std::sin(2.0 * M_PI * 220.0 * i / rate);
    const auto inside = tracing::analyze(detector, window.data(), tracing::kWindowSize, -60.0f, 0.5f, 48, 72);
    const auto outside = tracing::analyze(detector, window.data(), tracing::kWindowSize, -60.0f, 0.5f, 60, 84);
    check(inside.gatesPassed && inside.note == 57, "A3 inside the singer's range is a note");
    check(!outside.gatesPassed, "A3 below the singer's range is ignored");
    check(inside.levelDb > -10.0f && inside.levelDb < -6.0f, "the hop reports its level");
    std::printf("ok   note detection filters and range\n");
}

void testMatchKeys() {
    using namespace scale;
    int keys[12];
    auto maskOf = [](std::initializer_list<int> notes) {
        uint16_t m = 0;
        for (int n : notes) m |= (uint16_t)(1u << n);
        return m;
    };
    // C D E F G A B: exactly C major, then A minor.
    int count = matchKeys(maskOf({0, 2, 4, 5, 7, 9, 11}), keys, 12);
    check(count == 2 && keys[0] == 0 + 16 * Major && keys[1] == 9 + 16 * Minor, "the white keys name C major then A minor");
    // G major: F# instead of F.
    count = matchKeys(maskOf({7, 9, 11, 0, 2, 4, 6}), keys, 12);
    check(count >= 1 && keys[0] == 7 + 16 * Major, "G major's notes name G major first");
    // C E G: no scale is exactly a triad, so the keys holding it with fewest extras.
    count = matchKeys(maskOf({0, 4, 7}), keys, 12);
    bool hasC = false;
    for (int i = 0; i < count; ++i) hasC = hasC || keys[i] == 0 + 16 * Major;
    check(count > 1 && hasC, "a C major triad fits several keys, C major among them");
    check(matchKeys(maskOf({0, 4}), keys, 12) == 0, "two notes name no key");
    count = matchKeys(maskOf({0, 2, 4, 7, 9}), keys, 12);
    check(count >= 1 && keys[0] == 0 + 16 * MajorPentatonic, "C D E G A names C major pentatonic");
    std::printf("ok   chosen notes name their key\n");
}

void testTakeContinuity() {
    const double rate = 48000.0;
    check(TimelineAudio::continuesTake(1024, 1024, rate), "an exact continuation continues the take");
    check(TimelineAudio::continuesTake(1025, 1024, rate), "a one-sample rounding jump continues the take");
    check(TimelineAudio::continuesTake(1023, 1024, rate), "a one-sample step back continues the take");
    check(TimelineAudio::continuesTake(1024 + 480, 1024, rate), "a 10 ms jump continues the take");
    check(!TimelineAudio::continuesTake(1024 + 4800, 1024, rate), "a 100 ms jump starts a new take");
    check(!TimelineAudio::continuesTake(0, 96000, rate), "a loop back to the start starts a new take");
    std::printf("ok   take continuity tolerates host rounding\n");
}

// A note whose octave was heard wrong keeps its sound once that's put right.
void testOctaveOffset() {
    auto audio = std::make_unique<TimelineAudio>();
    recordTone(*audio, 57.0, 1.5);
    std::vector<float> curve((size_t)(1.5 * kRate) / TimelineAudio::kHopSize, 69.0f);
    audio->loadCurve(0, curve.data(), (int64_t)curve.size());  // traced an octave high
    PsolaRenderer renderer;
    renderer.prepare(kRate, 512);
    auto edits = singleNote(0.1, 1.4, 0.1, 1.4, 57.0, 57.0, 1.5);
    edits->notes[0].octaveOffset = -12.0f;
    std::vector<float> same = renderSpan(renderer, *audio, *edits, 1.5);
    check(near(detectHz(same, 0.6), 220.0, 2.0), "moving a note to its real octave doesn't change its sound");
    check(near(rms(same, 0.4, 0.9), 0.32, 0.08), "or its level");

    renderer.reset();
    edits->notes[0].pitch = 59.0;
    edits->notes[0].driftAmount = 1.0f;
    std::vector<float> up = renderSpan(renderer, *audio, *edits, 1.5);
    check(near(detectHz(up, 0.6), midiToHz(59.0), 3.0), "and edits move it from there");
}

// `seconds` of a tone, `odd` being the level of its odd harmonics: near 0 it
// sounds an octave up.
std::vector<float> hollowTone(double pitch, double odd, double seconds) {
    std::vector<float> samples((size_t)(seconds * kRate));
    for (size_t i = 0; i < samples.size(); ++i) {
        const double phase = 2.0 * M_PI * midiToHz(pitch) * (double)i / kRate;
        for (int h = 1; h <= 8; ++h) {
            samples[i] += (float)(0.2 * (h % 2 ? odd : 1.0) / h * std::sin(h * phase));
        }
    }
    return samples;
}

void testVoiceRange() {
    const auto heardOf = [](const std::vector<float>& input, tracing::VoiceRange voice, std::vector<float>* played = nullptr) {
        LiveCorrector corrector;
        corrector.prepare(kRate, 64, false);
        LiveCorrector::Settings settings;
        settings.gateDb = -60.0;
        settings.voice = voice;
        corrector.setSettings(settings);
        std::vector<float> output(input.size(), 0.0f);
        for (size_t at = 0; at + 64 <= input.size(); at += 64) {
            corrector.process(&input[at], &output[at], 64, false);
        }
        if (played) *played = output;
        return corrector.detectedPitch();
    };
    // What the parameters give with the widest range, C1 to C7.
    const tracing::VoiceRange any = {23.5, 96.5};
    const std::vector<float> hollow = hollowTone(50.0, 0.04, 0.6);
    check(near(heardOf(hollow, any), 62.0, 0.5), "a hollow note is heard an octave high in Live");
    check(near(heardOf(hollow, {39.5, 57.5}), 50.0, 0.5), "unless the singer's range says it can't be");
    const std::vector<float> plain = hollowTone(67.0, 1.0, 0.6);
    check(near(heardOf(plain, {39.5, 57.5}), 67.0, 0.5), "a clear note outside the range is still followed");
    check(near(heardOf(hollowTone(45.0, 1.0, 0.6), {47.5, 72.5}), 45.0, 0.5), "below it too");
    std::vector<float> asBefore, withAny;
    heardOf(hollow, {}, &asBefore);
    heardOf(hollow, any, &withAny);
    check(asBefore == withAny, "any voice changes nothing");
}

// Marks on notes that might be an octave off.
void testDoubtfulNotes() {
    const auto marks = [](const std::vector<float>& samples) {
        OfflineTracer tracer;
        tracer.trace(samples.data(), (int64_t)samples.size(), kRate, 0, TraceOptions{});
        std::vector<std::pair<long, int>> found;
        for (int32_t i = 0; i < tracer.eventCount(); ++i) {
            const TraceEvent event = tracer.eventAt(i);
            if (event.kind == TraceEvent::NoteStart) {
                found.emplace_back(std::lround(event.value), (int)event.otherOctave);
            }
        }
        return found;
    };
    for (const synthvocal::Phrase& phrase : synthvocal::phrases()) {
        const auto found = marks(synthvocal::render(phrase, kRate));
        check(std::none_of(found.begin(), found.end(), [](const auto& note) { return note.second != 0; }),
              "clear notes aren't marked");
    }
    // Next to nothing at the real pitch: heard an octave high, and marked so.
    check(marks(hollowTone(60.0, 0.02, 0.6)) == std::vector<std::pair<long, int>>{{72, -12}},
          "a note heard in the wrong octave is marked with the other one");
}

void testPassAudio() {
    PassAudio pass;
    std::vector<float> block(1000), got(1000);
    bool same = true;
    float next = 0.0f, expected = 0.0f;
    PassAudioBlock read;
    for (int round = 0; round < 400; ++round) {  // several times round the buffer
        for (float& sample : block) sample = next++;
        pass.write(round * 1000, block.data(), 1000, round == 0);
        same = same && pass.next(read) && read.start == round * 1000 && read.count == 1000 && read.startsPass == (round == 0);
        pass.read(got.data(), read.count);
        for (float sample : got) same = same && sample == expected++;
    }
    check(same, "a pass's audio comes through in order");
    check(!pass.next(read), "and only once");
    for (int64_t at = 0; at < PassAudio::kCapacity + 5000; at += 1000) {
        pass.write(at, block.data(), 1000, at == 0);
    }
    int64_t total = 0;
    while (pass.next(read)) {
        pass.read(got.data(), read.count);
        total += read.count;
    }
    check(total <= PassAudio::kCapacity && total > PassAudio::kCapacity - 1000, "what doesn't fit is left out whole");
}

int main() {
    testTimelineAudio();
    testEditModel();
    testKeptRegions();
    testExchangeAndQueue();
    testNoteTracer();
    testOfflineTracer();
    testNoteRecognition();
    testImportOptions();
    testNoteDetectionParameters();
    testTakeContinuity();
    testMatchKeys();
    testNoteDetectionInput();
    testRendererPitchShift();
    testRendererCorrection();
    testOctaveOffset();
    testCorrectedTuning();
    testRendererSmoothness();
    testLowLatencySmoothness();
    testLiveOctaves();
    testDriftingNoteStaysWhole();
    testSlidesArentNotes();
    testFastRuns();
    testSettledOctaves();
    testDoubtfulNotes();
    testVoiceRange();
    testPassAudio();
    testRendererTimeStretch();
    testRendererPassThrough();
    testRendererVibratoAndTransition();
    testCorrectedSlides();
    testRendererDrawnCurve();
    testQuantize();
    testResample();
    testScale();
    testKeyDetection();
    testLiveCorrection();
    testLiveLatency();
    testLiveStreaming();
    testLiveAutoKey();
    testLiveFormantCharacter();
    testLevelWhenMoved();
    testMidiTarget();
    std::printf("\n%s (%d failed)\n", failures == 0 ? "All tests passed" : "Tests failed", failures);
    return failures == 0 ? 0 : 1;
}
