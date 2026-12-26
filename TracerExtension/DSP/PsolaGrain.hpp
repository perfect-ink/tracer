#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

/*
 The two steps of time-domain PSOLA that every Tracer renderer shares, written
 against any audio source with sampleAt(int64_t) and readInterpolated(double):
 the recorded timeline (PsolaRenderer) and the live input ring (LiveCorrector).
 Render-thread safe: only LevelMatcher::prepare allocates.
 */
namespace psola {

/*
 Finds the strongest peak in [lo, hi]. At voiced onset (polarity 0) it locks
 onto the sign of the first peak, so consecutive grains are cut around the
 same point of each cycle.
 */
template <typename Source>
int64_t findPeak(const Source& source, int64_t lo, int64_t hi, int& polarity) {
    int64_t best = lo;
    float bestValue = -1.0e30f;
    for (int64_t i = lo; i <= hi; ++i) {
        float sample = source.sampleAt(i);
        float value = polarity == 0 ? std::fabs(sample) : sample * (float)polarity;
        if (value > bestValue) {
            bestValue = value;
            best = i;
        }
    }
    if (polarity == 0) {
        polarity = source.sampleAt(best) < 0.0f ? -1 : 1;
    }
    return best;
}

// 4-point Hermite interpolation between y1 and y2.
inline float hermite(float y0, float y1, float y2, float y3, float fraction) {
    const float c1 = 0.5f * (y2 - y0);
    const float c2 = y0 - 2.5f * y1 + 2.0f * y2 - 0.5f * y3;
    const float c3 = 0.5f * (y3 - y0) + 1.5f * (y1 - y2);
    return ((c3 * fraction + c2) * fraction + c1) * fraction + y1;
}

/*
 Chooses where each voiced grain is cut, so every grain sits at the same point
 of its cycle as the one before. The strongest peak alone can't do that: many
 vowels have two nearly equal peaks per cycle, and flipping between them
 sounds rough. So the first grain goes on a peak, and each one after it goes
 where the waveform best matches the previous grain, a whole number of
 periods on.
 */
class GrainAligner {
public:
    void unlock() { mLocked = false; }

    // The centre, near `wanted`, for a grain of a voice with `period` samples per cycle.
    template <typename Source>
    double place(const Source& source, double wanted, double period) {
        const auto half = std::max<int64_t>(1, std::llround(period));
        const auto middle = (int64_t)std::llround(wanted);
        if (!mLocked) {
            int polarity = 0;
            mCenter = (double)findPeak(source, middle - half / 2, middle + half / 2, polarity);
            mLocked = true;
            return mCenter;
        }
        const double cycles = std::round((wanted - mCenter) / period);
        if (cycles == 0.0) {
            return mCenter;  // the same cycle again
        }
        // Matching starts from a whole sample. What the rounding takes has to go
        // back, or each grain slips a little and the note goes out of tune.
        const auto reference = (int64_t)std::llround(mCenter);
        const double rounded = mCenter - (double)reference;
        const double predicted = mCenter + cycles * period;
        if (std::fabs(cycles) <= kMaxCycles) {
            const auto near = (int64_t)std::llround(predicted);
            const auto reach = std::max<int64_t>(2, (int64_t)std::ceil(period * kSearch));
            double match = 0.0;
            const double found = bestMatch(source, reference, near - reach, near + reach, half, match);
            if (match >= kGoodMatch) {
                mCenter = found + rounded;
                return mCenter;
            }
        }
        // Playback jumped, or the sound changed: line up as well as possible.
        double match = 0.0;
        mCenter = bestMatch(source, reference, middle - half / 2, middle + half / 2, half, match) + rounded;
        return mCenter;
    }

private:
    static constexpr double kSearch = 0.12;     // of a period, either side of the predicted centre
    static constexpr double kGoodMatch = 0.6;   // correlation, 1 = identical
    static constexpr double kMaxCycles = 3.0;

    // Where in [lo, hi] a cycle matches the one around `reference` best, to a
    // fraction of a sample. `match` gets the correlation there.
    template <typename Source>
    static double bestMatch(const Source& source, int64_t reference, int64_t lo, int64_t hi, int64_t cycle, double& match) {
        const int64_t reach = cycle / 2;
        double referencePower = 1.0e-9;
        for (int64_t i = -reach; i <= reach; ++i) {
            const double x = source.sampleAt(reference + i);
            referencePower += x * x;
        }
        const auto correlation = [&](int64_t at) {
            double dot = 0.0, power = 1.0e-9;
            for (int64_t i = -reach; i <= reach; ++i) {
                const double y = source.sampleAt(at + i);
                dot += (double)source.sampleAt(reference + i) * y;
                power += y * y;
            }
            return dot / std::sqrt(power * referencePower);
        };
        int64_t best = lo;
        double before = -1.0, peak = -2.0, after = -1.0, last = -1.0;
        bool wantsAfter = false;
        for (int64_t at = lo; at <= hi; ++at) {
            const double value = correlation(at);
            if (wantsAfter) {
                after = value;
                wantsAfter = false;
            }
            if (value > peak) {
                before = last;
                peak = value;
                best = at;
                wantsAfter = true;
            }
            last = value;
        }
        match = peak;
        // A parabola through the peak and its neighbours, when it has both.
        const double curvature = before - 2.0 * peak + after;
        const double fraction = best > lo && best < hi && curvature < 0.0
            ? std::clamp(0.5 * (before - after) / curvature, -0.5, 0.5) : 0.0;
        return (double)best + fraction;
    }

    bool mLocked = false;
    double mCenter = 0.0;
};

/*
 Finds the same point of the cycle after the one at `center`, by comparing the
 waveform around both. GrainAligner compares every sample at every lag; this
 looks coarsely first, so a live buffer never has to wait for it.
 */
struct CycleMatcher {
    // How far either side of the expected point it looks.
    static double reach(double period) { return std::max(2.0, period * 0.06); }

    template <typename Source>
    static double next(const Source& source, double center, double period) {
        const auto reference = (int64_t)std::llround(center);
        const auto half = std::max<int64_t>(1, (int64_t)(period * 0.5));
        const auto expected = (int64_t)std::llround(center + period);
        const auto range = (int64_t)std::ceil(reach(period));
        const auto coarse = std::max<int64_t>(1, (int64_t)(period / 64.0));

        const auto match = [&](int64_t at, int64_t step) {
            double dot = 0.0, power = 1.0e-9, referencePower = 1.0e-9;
            for (int64_t i = -half; i <= half; i += step) {
                const double x = source.sampleAt(reference + i);
                const double y = source.sampleAt(at + i);
                dot += x * y;
                power += y * y;
                referencePower += x * x;
            }
            return dot / std::sqrt(power * referencePower);
        };
        const auto strongest = [&](int64_t lo, int64_t hi, int64_t step) {
            int64_t best = lo;
            double bestMatch = -2.0;
            for (int64_t at = lo; at <= hi; at += step) {
                const double value = match(at, step);
                if (value > bestMatch) {
                    bestMatch = value;
                    best = at;
                }
            }
            return best;
        };
        int64_t best = strongest(expected - range, expected + range, coarse);
        if (coarse > 1) {
            best = strongest(best - coarse, best + coarse, 1);
        }
        const double before = match(best - 1, 1), peak = match(best, 1), after = match(best + 1, 1);
        // The sound changed, or the peak lies outside the range: trust the period.
        if (peak < 0.6 || before > peak || after > peak) {
            return center + period;
        }
        const double curvature = before - 2.0 * peak + after;
        const double fraction = curvature < 0.0 ? 0.5 * (before - after) / curvature : 0.0;
        // `reference` is `center` rounded; put back what the rounding took.
        return (double)best + fraction + (center - (double)reference);
    }
};

/*
 Adds a two-period Hann grain cut around `center` into `out`, centred on
 `mark` (in samples from out[0]). Both can fall between samples; rounding
 them would make the pitch of high notes shake. A formant ratio other than 1
 reads the grain faster or slower, which moves the formants.
 */
template <typename Source>
void addGrain(const Source& source, double center, int64_t half, double formantRatio, float gain,
              float* out, double mark, int64_t outSize) {
    const auto first = std::max<int64_t>(0, (int64_t)std::ceil(mark - (double)half));
    const auto last = std::min<int64_t>(outSize - 1, (int64_t)std::floor(mark + (double)half));
    const double windowStep = M_PI / (double)half;
    const bool aligned = std::fabs(formantRatio - 1.0) <= 1.0e-4 && std::floor(center - mark) == center - mark;
    for (int64_t i = first; i <= last; ++i) {
        const double offset = (double)i - mark;
        const float window = (float)(0.5 + 0.5 * std::cos(windowStep * offset));
        const float sample = aligned ? source.sampleAt((int64_t)std::llround(center + offset))
                                     : source.readInterpolated(center + offset * formantRatio);
        out[i] += sample * window * gain;
    }
}

/*
 Keeps a voice as loud as it was sung. Moving its pitch or its formants puts
 the harmonics at other points of the vowel's peaks, which can take several dB
 off a held note. A steady voice repeats one grain every `spacing` samples, so
 folding the grain onto itself at that spacing gives a cycle of the output, and
 the gain is what makes that cycle's power match the sung one's.
 */
class LevelMatcher {
public:
    void prepare(double sampleRate, double maxPeriod) {
        mEaseSamples = kEaseSeconds * sampleRate;
        mCycle.assign(2 * (size_t)std::ceil(maxPeriod) + 3, 0.0f);
        reset();
    }

    // The next grain starts afresh instead of easing from the last one.
    void reset() { mFresh = true; }

    // The gain for a voiced grain, on top of spacing / half.
    template <typename Source>
    float voiced(const Source& source, double center, int64_t half, double formantRatio, double spacing) {
        const bool moved = std::fabs(spacing / (double)half - 1.0) > kMoved || std::fabs(formantRatio - 1.0) > kMoved;
        return ease(moved ? match(source, center, half, formantRatio, spacing) : 1.0, (double)half);
    }

    float unvoiced(double period) { return ease(1.0, period); }

private:
    static constexpr double kEaseSeconds = 0.015;
    static constexpr double kMostChange = 4.0;  // 12 dB either way
    static constexpr double kMoved = 0.002;     // about 3 cents; rounding `half` alone is less for most voices

    float ease(double gain, double samples) {
        mGain = mFresh ? gain : mGain + (1.0 - std::exp(-samples / mEaseSamples)) * (gain - mGain);
        mFresh = false;
        return (float)mGain;
    }

    template <typename Source>
    double match(const Source& source, double center, int64_t half, double formantRatio, double spacing) {
        half = std::min<int64_t>(half, ((int64_t)mCycle.size() - 1) / 2);
        const auto cycle = std::clamp<int64_t>(std::llround(spacing), 1, 2 * half + 1);
        std::fill(mCycle.begin(), mCycle.begin() + cycle, 0.0f);
        const auto middle = (int64_t)std::llround(center);
        const double windowStep = M_PI / (double)half;
        double sung = 0.0;
        int64_t slot = 0;
        for (int64_t i = -half; i <= half; ++i) {
            const double window = 0.5 + 0.5 * std::cos(windowStep * (double)i);
            const double sample = source.sampleAt(middle + i);
            sung += window * sample * sample;
            mCycle[(size_t)slot] += (float)window * source.readInterpolated(center + (double)i * formantRatio);
            slot = slot + 1 == cycle ? 0 : slot + 1;
        }
        double played = 0.0;
        for (int64_t i = 0; i < cycle; ++i) {
            played += (double)mCycle[(size_t)i] * (double)mCycle[(size_t)i];
        }
        played *= spacing / (double)half;  // the grains play at spacing / half, once every `spacing` samples
        if (sung < 1.0e-9 || played < 1.0e-12) {
            return 1.0;
        }
        return std::clamp(std::sqrt(sung / played), 1.0 / kMostChange, kMostChange);
    }

    std::vector<float> mCycle;
    double mEaseSamples = 720.0;
    double mGain = 1.0;
    bool mFresh = true;
};

}  // namespace psola
