#include "YinPitchDetector.hpp"

#include <algorithm>
#include <cmath>

void YinPitchDetector::prepare(double sampleRate, int windowSize) {
    mSampleRate = sampleRate;
    mWindowSize = windowSize;
    // windowSize/2 is what actually bounds the lowest detectable frequency in
    // practice (a full period must fit inside the window); kMinFrequencyHz is
    // an aspirational floor that only binds at larger windows/sample rates.
    mMaxLag = std::min(windowSize / 2, (int)(sampleRate / kMinFrequencyHz));
    mDifference.assign(mMaxLag + 1, 0.0);
    mCmndf.assign(mMaxLag + 1, 0.0);
}

void YinPitchDetector::computeCmndf(const float* window) {
    // Difference function: d(tau) = sum_i (x[i] - x[i+tau])^2
    mDifference[0] = 0.0;
    for (int tau = 1; tau <= mMaxLag; ++tau) {
        // Eight running sums let the compiler use SIMD: this loop is nearly all
        // of the cost, and it has to fit inside one small audio buffer.
        float sums[8] = {};
        const int count = mWindowSize - tau;
        const float* delayed = window + tau;
        int i = 0;
        for (; i + 8 <= count; i += 8) {
            for (int lane = 0; lane < 8; ++lane) {
                const float delta = window[i + lane] - delayed[i + lane];
                sums[lane] += delta * delta;
            }
        }
        double sum = 0.0;
        for (; i < count; ++i) {
            const double delta = (double)window[i] - (double)delayed[i];
            sum += delta * delta;
        }
        for (float lane : sums) {
            sum += (double)lane;
        }
        mDifference[tau] = sum;
    }

    // Cumulative mean normalized difference function.
    mCmndf[0] = 1.0;
    double runningSum = 0.0;
    for (int tau = 1; tau <= mMaxLag; ++tau) {
        runningSum += mDifference[tau];
        mCmndf[tau] = (runningSum > 0.0) ? (mDifference[tau] * (double)tau / runningSum) : 1.0;
    }
}

void YinPitchDetector::refine(int tau, double& refinedTau, double& minValue) const {
    refinedTau = (double)tau;
    minValue = mCmndf[tau];
    if (tau > 0 && tau < mMaxLag) {
        const double y0 = mCmndf[tau - 1];
        const double y1 = mCmndf[tau];
        const double y2 = mCmndf[tau + 1];
        const double denom = y0 - 2.0 * y1 + y2;
        if (std::abs(denom) > 1.0e-12) {
            const double shift = std::clamp(0.5 * (y0 - y2) / denom, -1.0, 1.0);
            refinedTau = (double)tau + shift;
            minValue = y1 - 0.25 * (y0 - y2) * shift;
        }
    }
}

int YinPitchDetector::withoutOctaveError(int tau) const {
    // Refined, since a high note's narrow dip can fall between samples.
    double lag = 0.0, dip = 0.0;
    refine(tau, lag, dip);
    for (int multiple = 2; multiple <= 3; ++multiple) {
        const int middle = (int)std::lround(lag * multiple);
        const int lo = middle - tau / 8;
        const int hi = std::min(middle + tau / 8, mMaxLag - 1);
        if (middle > hi) {
            break;
        }
        const auto deepest = (int)(std::min_element(mCmndf.begin() + lo, mCmndf.begin() + hi + 1) - mCmndf.begin());
        double longerLag = 0.0, longerDip = 0.0;
        refine(deepest, longerLag, longerDip);
        if (longerDip < dip * kOctaveDepth && dip - longerDip > kOctaveMargin) {
            return deepest;
        }
    }
    return tau;
}

int YinPitchDetector::candidates(const float* window, PitchCandidate* out, int maxCount) {
    if (mMaxLag < 3 || mWindowSize <= 0 || maxCount <= 0) {
        return 0;
    }
    computeCmndf(window);
    int count = 0;
    for (int tau = 2; tau < mMaxLag && count < maxCount; ++tau) {
        if (mCmndf[tau] >= kCandidateCeiling || mCmndf[tau] > mCmndf[tau - 1] || mCmndf[tau] > mCmndf[tau + 1]) {
            continue;
        }
        double refinedTau = 0.0, minValue = 1.0;
        refine(tau, refinedTau, minValue);
        if (refinedTau <= 0.0) {
            continue;
        }
        const double frequency = mSampleRate / refinedTau;
        if (frequency < kMinFrequencyHz || frequency > kMaxFrequencyHz) {
            continue;
        }
        out[count++] = PitchCandidate{frequency, std::clamp(minValue, 0.0, 1.0)};
    }
    return count;
}

int YinPitchDetector::movedInside(int tau, double lowTau, double highTau) const {
    const int first = std::max(2, (int)std::ceil(lowTau));
    const int last = std::min(mMaxLag - 1, (int)std::floor(highTau));
    const auto isDip = [&](int t) { return mCmndf[t] <= mCmndf[t - 1] && mCmndf[t] <= mCmndf[t + 1]; };
    double deepest = kRangeCeiling;
    for (int t = first; t <= last; ++t) {
        if (isDip(t)) {
            deepest = std::min(deepest, mCmndf[t]);
        }
    }
    for (int t = first; deepest < kRangeCeiling && t <= last; ++t) {
        if (isDip(t) && mCmndf[t] <= deepest + kRangeMargin) {
            double lag = 0.0, here = 0.0, inside = 0.0;
            refine(tau, lag, here);
            refine(t, lag, inside);
            return tau > highTau || inside < here * kDeeperShare - kDeeperBy ? t : tau;
        }
    }
    return tau;
}

PitchEstimate YinPitchDetector::analyze(const float* window, double lowestHz, double highestHz) {
    PitchEstimate result;
    if (mMaxLag < 2 || mWindowSize <= 0) {
        return result;
    }
    computeCmndf(window);

    // Absolute threshold: first dip below threshold, refined to its local minimum.
    int tauEstimate = -1;
    for (int tau = 2; tau < mMaxLag; ++tau) {
        if (mCmndf[tau] < kAbsoluteThreshold) {
            while (tau + 1 < mMaxLag && mCmndf[tau + 1] < mCmndf[tau]) {
                ++tau;
            }
            tauEstimate = withoutOctaveError(tau);
            break;
        }
    }

    // Nothing cleared the threshold: fall back to the global minimum and let
    // the resulting (low) confidence value tell the caller to distrust it.
    if (tauEstimate < 0) {
        int bestTau = 2;
        double bestValue = mCmndf[2];
        for (int tau = 3; tau < mMaxLag; ++tau) {
            if (mCmndf[tau] < bestValue) {
                bestValue = mCmndf[tau];
                bestTau = tau;
            }
        }
        tauEstimate = bestTau;
    }

    const double lowTau = mSampleRate / highestHz;
    const double highTau = lowestHz > 0.0 ? mSampleRate / lowestHz : (double)mMaxLag;
    if (tauEstimate < lowTau || tauEstimate > highTau) {
        tauEstimate = movedInside(tauEstimate, lowTau, highTau);
    }

    // Parabolic interpolation around the chosen minimum for sub-sample lag accuracy.
    double refinedTau = 0.0;
    double minValue = 1.0;
    refine(tauEstimate, refinedTau, minValue);

    if (refinedTau <= 0.0) {
        return result;
    }

    double frequency = mSampleRate / refinedTau;
    if (frequency < kMinFrequencyHz || frequency > kMaxFrequencyHz) {
        return result;
    }

    result.frequencyHz = frequency;
    result.confidence = std::clamp(1.0 - minValue, 0.0, 1.0);
    result.valid = true;
    return result;
}
