#pragma once

#include <cmath>
#include <cstdint>

/*
 The two steps of time-domain PSOLA that every Tracer renderer shares, written
 against any audio source with sampleAt(int64_t) and readInterpolated(double):
 the recorded timeline (PsolaRenderer) and the live input ring (LiveCorrector).
 Render-thread safe: no allocation.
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

/*
 Adds a two-period Hann grain cut around `center` into `out`, where
 out[outBase + half] lines up with the centre. A formant ratio other than 1
 reads the grain faster or slower, which moves the formants.
 */
template <typename Source>
void addGrain(const Source& source, int64_t center, int64_t half, double formantRatio, float gain,
              float* out, int64_t outBase, int64_t outSize) {
    const bool shiftFormants = std::fabs(formantRatio - 1.0) > 1.0e-4;
    const int64_t grainLength = half * 2 + 1;
    const double windowStep = 2.0 * M_PI / (double)(grainLength - 1);
    for (int64_t i = 0; i < grainLength; ++i) {
        const int64_t outIndex = outBase + i;
        if (outIndex < 0 || outIndex >= outSize) {
            continue;
        }
        const float window = (float)(0.5 - 0.5 * std::cos(windowStep * (double)i));
        const float sample = shiftFormants
            ? source.readInterpolated((double)center + (double)(i - half) * formantRatio)
            : source.sampleAt(center - half + i);
        out[outIndex] += sample * window * gain;
    }
}

}  // namespace psola
