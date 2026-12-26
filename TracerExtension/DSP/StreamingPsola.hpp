#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>

#include "PsolaGrain.hpp"

/*
 StreamingPsola

 The low-latency half of Live mode: PSOLA that writes each grain sample by
 sample as the input arrives, instead of waiting until the whole grain (and
 the pitch at its middle) has been heard. Three things keep the delay short:

 - A grain's later samples only need input from later on, so nothing waits
   for a grain to be complete.
 - A sung cycle repeats, so the next cycle's peak is predicted from the last
   one heard plus whole periods.
 - The pitch is the latest one known. The spacing of the grains sets the
   output pitch, so an estimate a few milliseconds old still lands in tune.

 The delay has to cover half a period for grains to sit exactly where they
 were sung. Longer periods than that play a cycle that is up to half a period
 older, so nothing breaks below that pitch.

 `position` is always an absolute sample of the input; the output sample for
 `position` comes out once position + delay has been heard. Render-thread
 safe: no allocation.
 */
class StreamingPsola {
public:
    struct Voice {
        double period = 0.0;    // sung period in samples, 0 = unvoiced
        double ratio = 1.0;     // output pitch / sung pitch
        double formant = 1.0;
    };

    void prepare(double sampleRate, int delay, double unvoicedPeriod, double maxPeriod) {
        mLevel.prepare(sampleRate, maxPeriod);
        mDelay = delay;
        mUnvoicedPeriod = unvoicedPeriod;
        reset();
    }

    void reset() {
        mGrains.fill(Grain{});
        mStarted = false;
        mLocked = false;
        mLevel.reset();
    }

    // The output sample for `position`, with input heard up to position + delay.
    template <typename Source>
    float render(const Source& source, int64_t position, const Voice& voice) {
        const bool voiced = voice.period > 0.0;
        if (voiced) {
            trackCycle(source, position + mDelay, voice.period);
        } else {
            mLocked = false;
        }
        if (!mStarted) {
            mNextMark = (double)position;
            mStarted = true;
        }

        const double period = voiced ? voice.period : mUnvoicedPeriod;
        while (mNextMark - period <= (double)position) {
            const double spacing = voiced ? std::clamp(period / voice.ratio, period * 0.25, period * 4.0) : period;
            Grain grain;
            grain.mark = mNextMark;
            grain.half = period;
            // When the period jumps, the grain is already due: fade it in from
            // here rather than starting partway up its window, which clicks.
            grain.attack = std::clamp(mNextMark - (double)position + 1.0, 1.0, period);
            grain.center = voiced ? centerFor(mNextMark, period, voice.formant) : mNextMark;
            grain.formant = voiced ? voice.formant : 1.0;
            // Overlapping Hann grains sum to period / spacing.
            const float level = voiced ? levelFor(source, position + mDelay, period, spacing, voice.formant)
                                       : mLevel.unvoiced(period);
            grain.gain = (float)(spacing / period) * level;
            mGrains[mNextGrain] = grain;
            mNextGrain = (mNextGrain + 1) % mGrains.size();
            mNextMark += spacing;
        }

        float sum = 0.0f;
        for (const Grain& grain : mGrains) {
            const double offset = (double)position - grain.mark;
            const double reach = offset < 0.0 ? grain.attack : grain.half;
            if (std::fabs(offset) >= reach) {
                continue;
            }
            const auto window = (float)(0.5 + 0.5 * std::cos(M_PI * offset / reach));
            sum += window * grain.gain * source.readInterpolated(grain.center + offset * grain.formant);
        }
        return sum;
    }

private:
    // Marks and centres fall between samples: rounding them would make the
    // pitch of high notes shake.
    struct Grain {
        double mark = 0.0;    // centre in the output
        double center = 0.0;  // centre in the input
        double half = 0.0;    // 0 = unused
        double attack = 0.0;  // samples from its start to `mark`, usually `half`
        double formant = 1.0;
        float gain = 0.0f;
    };

    // readInterpolated() looks this many samples ahead.
    static constexpr double kReadAhead = 2.0;

    /*
     Follows one point of the cycle. It starts on a peak, and moves on a cycle
     once enough of the next one has been heard to line the two up.
     */
    template <typename Source>
    void trackCycle(const Source& source, int64_t newest, double period) {
        if (!mLocked) {
            int polarity = 0;
            mCycle = (double)psola::findPeak(source, newest - (int64_t)period, newest, polarity);
            mLocked = true;
            return;
        }
        const double reach = psola::CycleMatcher::reach(period);
        while (mCycle + period * 1.5 + reach + kReadAhead <= (double)newest) {
            mCycle = psola::CycleMatcher::next(source, mCycle, period);
        }
    }

    // The point nearest `mark` whose grain never reads past the input.
    double centerFor(double mark, double period, double formant) const {
        const double ahead = std::min(period * 0.5, (double)mDelay - kReadAhead - std::max(0.0, formant - 1.0) * period);
        return mCycle + std::floor((mark + ahead - mCycle) / period) * period;
    }

    // The grain itself reads input that hasn't come yet, so its level comes
    // from the latest cycle that can be read whole.
    template <typename Source>
    float levelFor(const Source& source, int64_t newest, double period, double spacing, double formant) {
        const auto half = std::max<int64_t>(1, std::llround(period));
        const double latest = (double)newest - (double)half * std::max(1.0, formant) - kReadAhead;
        const double center = mCycle + std::floor((latest - mCycle) / period) * period;
        return mLevel.voiced(source, center, half, formant, spacing);
    }

    // Marks a quarter period apart (two octaves up) overlap eight grains, and
    // a drop in pitch can leave a few longer ones ringing.
    std::array<Grain, 16> mGrains{};
    size_t mNextGrain = 0;
    int mDelay = 0;
    double mUnvoicedPeriod = 240.0;
    bool mStarted = false;
    double mNextMark = 0.0;
    bool mLocked = false;
    double mCycle = 0.0;
    psola::LevelMatcher mLevel;
};
