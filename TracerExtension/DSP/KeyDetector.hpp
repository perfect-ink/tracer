#pragma once

#include <cmath>

/*
 Key detection (Krumhansl-Schmuckler): correlates how long each pitch class
 is sung against the major and minor key profiles in all 12 keys and picks
 the best match. Pure function of the 12 weights, so it's unit tested.
 */
namespace keydetect {

struct Key {
    int tonic = -1;     // 0 = C; -1 when there was nothing to go on
    bool minor = false;
    double score = 0.0; // correlation, -1...1
};

inline double correlation(const double* x, const double* y) {
    double meanX = 0.0, meanY = 0.0;
    for (int i = 0; i < 12; ++i) {
        meanX += x[i];
        meanY += y[i];
    }
    meanX /= 12.0;
    meanY /= 12.0;
    double numerator = 0.0, sumX = 0.0, sumY = 0.0;
    for (int i = 0; i < 12; ++i) {
        const double dx = x[i] - meanX;
        const double dy = y[i] - meanY;
        numerator += dx * dy;
        sumX += dx * dx;
        sumY += dy * dy;
    }
    return sumX > 0.0 && sumY > 0.0 ? numerator / std::sqrt(sumX * sumY) : 0.0;
}

// `weights[i]` is how long pitch class i (0 = C) was sung, in any unit.
inline Key detect(const double* weights) {
    static constexpr double kMajor[12] = {6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88};
    static constexpr double kMinor[12] = {6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17};
    Key best;
    best.score = -2.0;
    for (int tonic = 0; tonic < 12; ++tonic) {
        double rotated[12];
        for (int i = 0; i < 12; ++i) {
            rotated[i] = weights[(i + tonic) % 12];
        }
        for (int minor = 0; minor < 2; ++minor) {
            const double score = correlation(rotated, minor ? kMinor : kMajor);
            if (score > best.score) {
                best = Key{tonic, minor == 1, score};
            }
        }
    }
    if (best.score <= 0.0) {
        return Key{};
    }
    return best;
}

}  // namespace keydetect
