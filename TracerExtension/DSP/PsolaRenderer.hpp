#pragma once

#include <cstdint>
#include <vector>

#include "EditModel.hpp"
#include "TimelineAudio.hpp"

/*
 PsolaRenderer

 Plays recorded audio back with the person's note edits applied: new pitch,
 tuning correction, flattened drift, gain, formant shift and time stretch.

 It is time-domain PSOLA (pitch-synchronous overlap-add) over random-access
 audio. Synthesis marks are laid out in output time, one target period
 apart; each mark looks up where that moment was sung (EditSnapshot::
 sourceTime), takes a two-period Hann grain around the nearest pitch peak
 there and adds it into the output. Changing the mark spacing changes the
 pitch; changing which source time each mark reads from stretches time.
 Formants stay put unless a note asks to move them.

 The recording is fully known ahead of the playhead, so no latency is
 needed. Render-thread safe once prepared: no allocation, no locks.
 */
class PsolaRenderer {
public:
    void prepare(double sampleRate, int maxFrames);
    void reset();

    /*
     Renders [timelineStart, timelineStart + frameCount) in samples. Where the
     timeline wasn't recorded, `live` passes through.
     */
    void render(const TimelineAudio& audio, const EditSnapshot& edits, int64_t timelineStart,
                int frameCount, const float* live, float* output);

    // Smoothing for pitch and gain changes between notes.
    static constexpr double kGlideSeconds = 0.015;
    static constexpr double kMinFrequencyHz = 55.0;
    static constexpr double kMaxFrequencyHz = 1500.0;

private:
    struct Target {
        double shiftSemitones = 0.0;
        double gain = 1.0;
        double formantRatio = 1.0;
    };

    Target targetAt(const EditSnapshot& edits, double outputSeconds, float sungPitch) const;
    int64_t findPeak(const TimelineAudio& audio, int64_t lo, int64_t hi);

    double mSampleRate = 44100.0;
    int mMaxFrames = 0;
    double mMaxPeriod = 802.0;
    double mUnvoicedPeriod = 220.0;

    std::vector<float> mAccumulator;
    bool mStarted = false;
    int64_t mExpectedStart = 0;
    double mNextMark = 0.0;
    int mPolarity = 0;  // 0 = not locked

    double mShift = 0.0;
    double mGain = 1.0;
    double mFormant = 1.0;
};
