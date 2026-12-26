#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

#include "PitchTrack.hpp"
#include "Resampler.hpp"
#include "SwiftF0.hpp"

/*
 Which notes might be an octave off.

 A note is doubtful when a second pitch detector (SwiftF0) hears another
 octave and Tracer's own choice was a close call. Neither is enough alone:
 the second detector is wrong more often than Tracer is, and on a raspy voice
 most choices are close. So this only marks notes, and never moves them.

 Main or background thread; allocates.
 */
namespace octavecheck {

// How far apart the detectors must be to count as another octave.
constexpr float kFar = 7.0f;
// What each point of Tracer's own margin takes off the second detector's vote.
constexpr double kMarginWeight = 0.28;
constexpr double kDoubtful = 0.45;
// Notes with a wider margin than this stay clear whatever the second detector hears.
constexpr double kClearMargin = (1.0 - kDoubtful) / kMarginWeight;

/*
 For each note, the octave it could be instead: 12 or -12 semitones away, or
 0 when it's clear. `input` is what the notes were found in, and slots are
 `hop` samples long.
 */
inline std::vector<int> otherOctaves(const float* input, int64_t count, double sampleRate, int hop,
                                     const std::vector<pitchtrack::Note>& notes) {
    std::vector<int> others(notes.size(), 0);
    const double readingSeconds = swiftf0::kHop / swiftf0::kSampleRate;
    const double hopSeconds = (double)hop / sampleRate;
    const double seconds = (double)count / sampleRate;
    const double around = swiftf0::kContextHops * readingSeconds;

    size_t next = 0;
    while (next < notes.size()) {
        if (notes[next].octaveMargin >= kClearMargin) {
            ++next;
            continue;
        }
        // Close calls near each other are read in one go.
        const size_t firstNote = next;
        const double start = std::max(0.0, (double)notes[next].firstSlot * hopSeconds - around);
        double end = 0.0;
        for (; next < notes.size(); ++next) {
            if (notes[next].octaveMargin >= kClearMargin) {
                continue;
            }
            if (next != firstNote && (double)notes[next].firstSlot * hopSeconds - around > end) {
                break;
            }
            end = std::min(seconds, (double)(notes[next].lastSlot + 1) * hopSeconds + around);
        }
        const auto firstReading = (int64_t)std::floor(start / readingSeconds);
        const auto lastReading = (int64_t)std::ceil(end / readingSeconds);
        std::vector<float> audio((size_t)((lastReading - firstReading) * swiftf0::kHop));
        resample::audio(input, count, 0, sampleRate, swiftf0::kSampleRate, audio.data(),
                        firstReading * swiftf0::kHop, (int64_t)audio.size());
        const std::vector<swiftf0::Reading> readings = swiftf0::read(audio);

        for (size_t i = firstNote; i < next; ++i) {
            const pitchtrack::Note& note = notes[i];
            if (note.octaveMargin >= kClearMargin) {
                continue;
            }
            double heard = 0.0, higher = 0.0, lower = 0.0;
            for (int64_t r = 0; r < (int64_t)readings.size(); ++r) {
                const double slot = (double)(firstReading + r) * readingSeconds / hopSeconds;
                if (slot < (double)note.firstSlot || slot > (double)note.lastSlot + 1.0) {
                    continue;
                }
                const swiftf0::Reading& reading = readings[(size_t)r];
                const float distance = reading.pitch - (float)note.pitch;
                heard += reading.confidence;
                higher += distance > kFar ? reading.confidence : 0.0;
                lower += distance < -kFar ? reading.confidence : 0.0;
            }
            if (heard <= 0.0) {
                continue;
            }
            const double doubt = (higher + lower) / heard - kMarginWeight * (double)note.octaveMargin;
            if (doubt > kDoubtful) {
                others[i] = higher > lower ? 12 : -12;
            }
        }
    }
    return others;
}

}  // namespace octavecheck
