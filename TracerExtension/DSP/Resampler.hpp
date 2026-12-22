#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

/*
 Resampling a saved take to the host's current sample rate, so recordings
 keep their pitch and timing when a session is opened at another rate.
 Takes are placed on the timeline by absolute sample, so both functions map
 absolute positions: output sample `outStart + k` reads input time
 (outStart + k) * fromRate / toRate. Main thread only; not render-safe.
 */
namespace resample {

constexpr int kHalfTaps = 32;

// Blackman-windowed sinc, low-passed at the lower of the two Nyquists.
inline void audio(const float* input, int64_t inputCount, int64_t inputStart, double fromRate, double toRate,
                  float* output, int64_t outputStart, int64_t outputCount) {
    const double step = fromRate / toRate;
    const double cutoff = std::min(1.0, toRate / fromRate);
    const double reach = kHalfTaps / cutoff;
    for (int64_t k = 0; k < outputCount; ++k) {
        const double position = (double)(outputStart + k) * step - (double)inputStart;
        const auto first = (int64_t)std::ceil(position - reach);
        const auto last = (int64_t)std::floor(position + reach);
        double sum = 0.0;
        for (int64_t i = std::max<int64_t>(0, first); i <= std::min(last, inputCount - 1); ++i) {
            const double x = (double)i - position;
            const double t = x / reach;  // -1...1 across the window
            const double window = 0.42 + 0.5 * std::cos(M_PI * t) + 0.08 * std::cos(2.0 * M_PI * t);
            const double arg = M_PI * x * cutoff;
            const double sinc = std::fabs(arg) < 1e-9 ? 1.0 : std::sin(arg) / arg;
            sum += (double)input[i] * cutoff * sinc * window;
        }
        output[k] = (float)sum;
    }
}

/*
 A pitch curve with one value per `hop` samples. Each new hop takes the old
 hop whose time holds the new hop's centre (pitches aren't interpolated, so
 unvoiced zeros stay zeros).
 */
inline void curve(const float* input, int64_t inputCount, int64_t inputFirstHop, double fromRate, double toRate,
                  int hop, float* output, int64_t outputFirstHop, int64_t outputCount) {
    for (int64_t k = 0; k < outputCount; ++k) {
        const double seconds = ((double)(outputFirstHop + k) * hop + hop / 2.0) / toRate;
        const auto index = (int64_t)std::floor(seconds * fromRate / hop) - inputFirstHop;
        output[k] = index >= 0 && index < inputCount ? input[index] : 0.0f;
    }
}

}  // namespace resample
