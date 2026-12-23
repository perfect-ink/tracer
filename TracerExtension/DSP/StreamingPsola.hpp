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

    void prepare(int delay, double unvoicedPeriod) {
        mDelay = delay;
        mUnvoicedPeriod = unvoicedPeriod;
        reset();
    }

    void reset() {
        mGrains.fill(Grain{});
        mStarted = false;
        mLocked = false;
        mPolarity = 0;
    }

    // The output sample for `position`, with input heard up to position + delay.
    template <typename Source>
    float render(const Source& source, int64_t position, const Voice& voice) {
        const bool voiced = voice.period > 0.0;
        if (voiced) {
            trackPeak(source, position + mDelay, voice.period);
        } else {
            mLocked = false;
            mPolarity = 0;
        }
        if (!mStarted) {
            mNextMark = (double)position;
            mStarted = true;
        }

        const double period = voiced ? voice.period : mUnvoicedPeriod;
        const auto half = std::max<int64_t>(1, std::llround(period));
        while (mNextMark - (double)half <= (double)position) {
            const auto mark = (int64_t)std::llround(mNextMark);
            const double spacing = voiced ? std::clamp(period / voice.ratio, period * 0.25, period * 4.0) : period;
            Grain grain;
            grain.mark = mark;
            grain.half = half;
            // When the period jumps, the grain is already due: fade it in from
            // here rather than starting partway up its window, which clicks.
            grain.attack = std::clamp<int64_t>(mark - position + 1, 1, half);
            grain.center = voiced ? centerFor(mark, period, voice.formant) : mark;
            grain.formant = voiced ? voice.formant : 1.0;
            // Overlapping Hann grains sum to period / spacing.
            grain.gain = (float)(spacing / period);
            mGrains[mNextGrain] = grain;
            mNextGrain = (mNextGrain + 1) % mGrains.size();
            mNextMark += spacing;
        }

        float sum = 0.0f;
        for (const Grain& grain : mGrains) {
            const int64_t offset = position - grain.mark;
            const int64_t reach = offset < 0 ? grain.attack : grain.half;
            if (std::llabs(offset) >= reach) {
                continue;
            }
            const auto window = (float)(0.5 + 0.5 * std::cos(M_PI * (double)offset / (double)reach));
            sum += window * grain.gain * psola::grainSample(source, grain.center, offset, grain.formant);
        }
        return sum;
    }

private:
    struct Grain {
        int64_t mark = 0;    // centre in the output
        int64_t center = 0;  // centre in the input
        int64_t half = 0;    // 0 = unused
        int64_t attack = 0;  // samples from its start to `mark`, usually `half`
        double formant = 1.0;
        float gain = 0.0f;
    };

    // Follows the strongest peak of each cycle once that cycle has been heard.
    template <typename Source>
    void trackPeak(const Source& source, int64_t newest, double period) {
        if (!mLocked) {
            mPeak = (double)psola::findPeak(source, newest - (int64_t)period, newest, mPolarity);
            mLocked = true;
            return;
        }
        // A narrow search stops the lock hopping to a rival peak.
        const double reach = period * 0.125;
        while (mPeak + period + reach <= (double)newest) {
            const double expected = mPeak + period;
            const auto lo = (int64_t)std::ceil(expected - reach);
            const auto hi = (int64_t)std::floor(expected + reach);
            const int64_t found = psola::findPeak(source, lo, hi, mPolarity);
            // A maximum at the edge is a slope, not a peak.
            mPeak = found > lo && found < hi ? (double)found : expected;
        }
    }

    // The cycle peak nearest `mark` whose grain never reads past the input.
    int64_t centerFor(int64_t mark, double period, double formant) const {
        const double ahead = std::min(period * 0.5, (double)mDelay - std::max(0.0, formant - 1.0) * period);
        const double cycles = std::floor(((double)mark + ahead - mPeak) / period);
        return (int64_t)std::floor(mPeak + cycles * period);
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
    double mPeak = 0.0;
    int mPolarity = 0;
};
