#pragma once

#include <cmath>
#include <cstdint>

#include "MidiMath.hpp"
#include "YinPitchDetector.hpp"

/*
 One analysis hop: YIN on a window, gated by level and confidence. Shared by
 the live kernel, the offline tracer and live correction, so all three hear
 a vocal the same way. Render-thread safe once the detector is prepared.
 */
namespace tracing {

constexpr int kWindowSize = 1024;
// NoteStateMachine confirms a note on its second matching hop.
constexpr int kConfirmHops = 1;

struct HopResult {
    bool gatesPassed = false;
    int note = -1;              // nearest MIDI note, -1 when gated
    double cents = 0.0;         // deviation from `note`
    uint8_t velocity = 0;
    double pitch = 0.0;         // fractional MIDI note, 0 when gated
    double frequencyHz = 0.0;   // as detected, even when gated
    float levelDb = -120.0f;    // the window's level
};

// How low and high the singer goes, as MIDI notes. Unlike the lowest and
// highest note, which silence what's outside them, this only settles which
// octave a doubtful pitch is in.
struct VoiceRange {
    double lowest = 0.0;
    double highest = 127.0;
};

inline float rms(const float* samples, int count) {
    double sumSquares = 0.0;
    for (int i = 0; i < count; ++i) {
        sumSquares += (double)samples[i] * (double)samples[i];
    }
    return (float)std::sqrt(sumSquares / (double)count);
}

inline HopResult analyze(YinPitchDetector& detector, const float* window, int windowSize,
                         float gateThresholdDb, float sensitivity,
                         int lowestNote = 0, int highestNote = 127, VoiceRange voice = {}) {
    HopResult result;
    PitchEstimate estimate = detector.analyze(window, midiToFrequency(voice.lowest), midiToFrequency(voice.highest));
    result.frequencyHz = estimate.frequencyHz;
    const float rmsDb = amplitudeToDecibels(rms(window, windowSize));
    result.gatesPassed = estimate.valid && rmsDb >= gateThresholdDb && estimate.confidence >= sensitivity;
    if (result.gatesPassed) {
        // Outside the singer's range counts as unvoiced: usually an octave error or noise.
        const double pitch = frequencyToMidiNoteFloat(estimate.frequencyHz);
        result.gatesPassed = pitch >= lowestNote - 0.5 && pitch <= highestNote + 0.5;
    }
    result.levelDb = rmsDb;
    if (result.gatesPassed) {
        result.note = frequencyToMidiNote(estimate.frequencyHz);
        result.cents = centsDeviation(estimate.frequencyHz, result.note);
        result.velocity = decibelsToVelocity(rmsDb, gateThresholdDb);
        result.pitch = frequencyToMidiNoteFloat(estimate.frequencyHz);
    }
    return result;
}

}  // namespace tracing
