// Unit tests for Tracer's platform-free DSP: the timeline recording, the edit
// model, note tracing and the PSOLA playback renderer. Plain C++20 with no
// framework, so they build anywhere with a compiler: `make test`.

#include "EditModel.hpp"
#include "NoteStateMachine.hpp"
#include "NoteTracer.hpp"
#include "PsolaRenderer.hpp"
#include "TimelineAudio.hpp"
#include "YinPitchDetector.hpp"

#include <cmath>
#include <cstdio>
#include <memory>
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

}  // namespace

int main() {
    testTimelineAudio();
    testEditModel();
    testExchangeAndQueue();
    testNoteTracer();
    testRendererPitchShift();
    testRendererCorrection();
    testRendererTimeStretch();
    testRendererPassThrough();
    std::printf("\n%s (%d failed)\n", failures == 0 ? "All tests passed" : "Tests failed", failures);
    return failures == 0 ? 0 : 1;
}
