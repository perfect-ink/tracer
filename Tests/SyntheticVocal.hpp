#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

#include "EditModel.hpp"

/*
 Synthetic sung phrases with known notes, for measuring note recognition.
 Each phrase has the things that trip a tracker up on a real vocal: scoops
 into notes, vibrato, a note repeated with only a dip in level between,
 breaths and "s" sounds, a voice whose fundamental is weaker than its
 second harmonic (the classic octave trap), low and high singers, and a
 noise floor.
 */
namespace synthvocal {

// A small fixed-seed generator, so every run hears the same noise.
struct Random {
    uint32_t state;
    explicit Random(uint32_t seed) : state(seed) {}
    double nextBipolar() {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        return (double)state / 2147483648.0 - 1.0;
    }
};

struct Note {
    double start;   // seconds
    double end;
    double pitch;   // MIDI note the singer means
    double scoop = 0.0;          // semitones below the note it starts from
    double vibratoDepth = 0.0;   // semitones, peak
    bool rearticulate = false;   // a dip in level just before, no gap
};

struct Phrase {
    const char* name;
    double seconds;
    double noiseDb = -60.0;
    double fundamentalLevel = 1.0;  // relative to the harmonic series
    std::vector<Note> notes;
    std::vector<std::pair<double, double>> breaths;  // noise bursts (start, end)
    std::vector<std::pair<double, double>> esses;    // bright noise bursts
};

inline std::vector<float> render(const Phrase& phrase, double rate) {
    const size_t count = (size_t)(phrase.seconds * rate);
    std::vector<float> out(count, 0.0f);
    Random random(12345);
    auto noise = [&] { return (double)random.nextBipolar(); };

    for (const Note& note : phrase.notes) {
        double phase = 0.0;
        const auto first = (size_t)(note.start * rate);
        const auto last = std::min(count, (size_t)(note.end * rate));
        for (size_t i = first; i < last; ++i) {
            const double t = (double)i / rate - note.start;
            const double length = note.end - note.start;
            // Scoop: start below and slide up over 80 ms.
            double pitch = note.pitch - note.scoop * std::max(0.0, 1.0 - t / 0.08);
            // Vibrato fades in after 150 ms.
            const double fade = std::clamp((t - 0.15) / 0.2, 0.0, 1.0);
            pitch += note.vibratoDepth * fade * std::sin(2.0 * M_PI * 5.5 * t);
            const double hz = 440.0 * std::pow(2.0, (pitch - 69.0) / 12.0);
            phase += 2.0 * M_PI * hz / rate;
            double level = std::min({1.0, t / 0.03, (length - t) / 0.04});
            if (note.rearticulate) {
                // A 15 dB dip over the first 60 ms, as with a soft consonant.
                level *= t < 0.06 ? 0.18 + 0.82 * (t / 0.06) : 1.0;
            }
            double sample = 0.0;
            for (int harmonic = 1; harmonic <= 12; ++harmonic) {
                if (harmonic * hz > 0.45 * rate) {
                    break;
                }
                // A falling spectrum with a formant bump around 2.5 harmonics.
                double gain = 1.0 / harmonic * (1.0 + 0.8 * std::exp(-std::pow(harmonic - 2.5, 2.0)));
                if (harmonic == 1) {
                    gain *= phrase.fundamentalLevel;
                }
                sample += gain * std::sin(harmonic * phase);
            }
            out[i] += (float)(0.2 * level * sample);
        }
    }

    double lowPassed = 0.0;
    for (auto [from, to] : phrase.breaths) {
        for (auto i = (size_t)(from * rate); i < std::min(count, (size_t)(to * rate)); ++i) {
            lowPassed += 0.2 * (noise() - lowPassed);
            out[i] += (float)(0.08 * lowPassed);
        }
    }
    double previous = 0.0;
    for (auto [from, to] : phrase.esses) {
        for (auto i = (size_t)(from * rate); i < std::min(count, (size_t)(to * rate)); ++i) {
            const double white = noise();
            out[i] += (float)(0.12 * (white - previous));  // high-passed: bright
            previous = white;
        }
    }
    const double floor = std::pow(10.0, phrase.noiseDb / 20.0);
    for (float& sample : out) {
        sample += (float)(floor * noise());
    }
    return out;
}

inline std::vector<Phrase> phrases() {
    std::vector<Phrase> all;

    Phrase melody{"melody with scoops and vibrato", 4.2, -55.0, 1.0, {}, {}, {}};
    melody.notes = {{0.20, 0.70, 60, 1.0}, {0.75, 1.25, 62, 0.0, 0.3}, {1.30, 2.20, 64, 1.5, 0.6},
                    {2.40, 2.80, 67, 0.0}, {2.85, 3.90, 65, 0.8, 0.5}};
    melody.breaths = {{2.22, 2.38}};
    all.push_back(melody);

    Phrase repeated{"repeated notes and consonants", 3.4, -55.0, 1.0, {}, {}, {}};
    repeated.notes = {{0.20, 0.60, 57}, {0.60, 1.00, 57, 0.0, 0.0, true}, {1.00, 1.40, 57, 0.0, 0.0, true},
                      {1.55, 2.10, 59, 0.5}, {2.25, 3.20, 60, 0.0, 0.4}};
    repeated.esses = {{1.42, 1.54}, {2.12, 2.24}};
    all.push_back(repeated);

    Phrase octaveTrap{"weak fundamental", 3.0, -55.0, 0.15, {}, {}, {}};
    octaveTrap.notes = {{0.20, 0.90, 52, 0.0, 0.4}, {1.00, 1.70, 55, 0.6}, {1.80, 2.80, 50, 0.0, 0.5}};
    all.push_back(octaveTrap);

    Phrase low{"low voice", 3.0, -50.0, 0.6, {}, {}, {}};
    low.notes = {{0.20, 0.90, 40, 0.0, 0.3}, {1.00, 1.80, 43}, {1.90, 2.80, 45, 1.0, 0.4}};
    low.breaths = {{0.92, 0.98}};
    all.push_back(low);

    Phrase high{"high voice with wide vibrato", 3.0, -55.0, 1.0, {}, {}, {}};
    high.notes = {{0.20, 1.20, 76, 0.0, 0.9}, {1.30, 2.00, 79, 1.0, 0.4}, {2.10, 2.90, 74, 0.0, 1.0}};
    all.push_back(high);

    Phrase noisy{"noisy room", 3.0, -32.0, 0.8, {}, {}, {}};
    noisy.notes = {{0.20, 0.90, 62, 0.5, 0.3}, {1.00, 1.70, 66}, {1.80, 2.80, 69, 0.0, 0.5}};
    noisy.esses = {{0.91, 0.99}};
    all.push_back(noisy);
    return all;
}

struct Score {
    int expected = 0;
    int found = 0;
    int correct = 0;  // right pitch, onset within 60 ms
    int octaveErrors = 0;

    double precision() const { return found ? (double)correct / found : 0.0; }
    double recall() const { return expected ? (double)correct / expected : 0.0; }
    double f1() const {
        const double p = precision(), r = recall();
        return p + r > 0 ? 2 * p * r / (p + r) : 0.0;
    }
};

struct FoundNote {
    double start;
    double end;
    double pitch;
};

// Matches each found note to at most one expected note.
inline Score score(const Phrase& phrase, const std::vector<FoundNote>& found) {
    Score result;
    result.expected = (int)phrase.notes.size();
    result.found = (int)found.size();
    std::vector<bool> used(phrase.notes.size(), false);
    for (const FoundNote& note : found) {
        for (size_t i = 0; i < phrase.notes.size(); ++i) {
            const Note& want = phrase.notes[i];
            if (used[i] || std::fabs(note.start - want.start) > 0.06) {
                continue;
            }
            const long semitones = std::lround(note.pitch) - std::lround(want.pitch);
            if (semitones == 0) {
                used[i] = true;
                ++result.correct;
            } else if (std::abs(semitones) == 12 || std::abs(semitones) == 19 || std::abs(semitones) == 24) {
                ++result.octaveErrors;
            }
            break;
        }
    }
    return result;
}

// The notes in a list of trace events.
inline std::vector<FoundNote> notesIn(const std::vector<TraceEvent>& events) {
    std::vector<FoundNote> notes;
    for (size_t i = 0; i < events.size(); ++i) {
        if (events[i].kind != TraceEvent::NoteStart) {
            continue;
        }
        for (size_t j = i + 1; j < events.size(); ++j) {
            if (events[j].kind == TraceEvent::NoteEnd && events[j].id == events[i].id) {
                notes.push_back({events[i].time, events[j].time, events[j].value});
                break;
            }
        }
    }
    return notes;
}

}  // namespace synthvocal
