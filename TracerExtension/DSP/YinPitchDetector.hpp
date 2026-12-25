#pragma once

#include <vector>

struct PitchEstimate {
    double frequencyHz = 0.0;
    double confidence = 0.0;
    bool valid = false;
};

// One dip in YIN's difference function: a possible period.
struct PitchCandidate {
    double frequencyHz = 0.0;
    double dip = 1.0;  // the normalized difference there; lower is more periodic
};

// Monophonic fundamental-frequency estimator (de Cheveigne & Kawahara, YIN).
// prepare() allocates; analyze() is render-thread safe once prepared.
class YinPitchDetector {
public:
    void prepare(double sampleRate, int windowSize);

    // `window` must point to exactly windowSize samples.
    PitchEstimate analyze(const float* window);

    // Every dip below kCandidateCeiling, in order of period (shortest
    // first), up to `maxCount`. Offline tracing keeps them all and picks the
    // likeliest line through them, rather than trusting one hop's best guess.
    int candidates(const float* window, PitchCandidate* out, int maxCount);

private:
    void computeCmndf(const float* window);
    // The refined lag and dip around a local minimum at `tau`.
    void refine(int tau, double& refinedTau, double& minValue) const;

    /*
     The period behind the dip at `tau`, which can be a half or a third of it.
     An "ee" can put nearly all of its sound in the second harmonic, so half
     the period almost repeats; the whole period then repeats clearly better.
     On a note that really is that high, twice its period repeats no better.
     */
    int withoutOctaveError(int tau) const;

    static constexpr double kAbsoluteThreshold = 0.10;
    static constexpr double kOctaveDepth = 0.5;    // how much shallower the longer period's dip must be
    static constexpr double kOctaveMargin = 0.01;  // and by at least this
    static constexpr double kCandidateCeiling = 0.8;
    static constexpr double kMinFrequencyHz = 55.0;
    static constexpr double kMaxFrequencyHz = 1500.0;

    double mSampleRate = 44100.0;
    int mWindowSize = 0;
    int mMaxLag = 0;

    std::vector<double> mDifference;
    std::vector<double> mCmndf;
};
