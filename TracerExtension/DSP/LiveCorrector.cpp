#include "LiveCorrector.hpp"

#include <algorithm>
#include <cmath>

#include "MidiMath.hpp"
#include "PsolaGrain.hpp"
#include "Scale.hpp"

void LiveCorrector::prepare(double sampleRate, int maxFrames, bool lowLatency) {
    mSampleRate = sampleRate;
    mMaxFrames = maxFrames;
    mLowLatency = lowLatency;
    mWindow = lowLatency ? 512 : 1024;
    mHop = mWindow / 4;
    // Half a window to know the pitch at a mark, plus up to a two-period
    // formant-shifted grain past it.
    mLatency = mWindow + mWindow / 2;
    mMaxPeriod = std::min((double)(mWindow / 2), std::ceil(sampleRate / 55.0));
    mMinPeriod = std::floor(sampleRate / 1500.0);
    mUnvoicedPeriod = std::round(sampleRate * 0.005);

    mDetector.prepare(sampleRate, mWindow);
    mWindowBuffer.assign((size_t)mWindow, 0.0f);

    size_t historySize = 1;
    while (historySize < (size_t)(mLatency + mWindow + maxFrames + 1024)) {
        historySize *= 2;
    }
    mHistory.data.assign(historySize, 0.0f);
    mHistory.mask = historySize - 1;
    mAccumulator.assign((size_t)maxFrames + (size_t)(2.0 * mMaxPeriod) + 16, 0.0f);
    reset();
}

void LiveCorrector::reset() {
    std::fill(mHistory.data.begin(), mHistory.data.end(), 0.0f);
    mHistory.written = 0;
    mHops.fill(Hop{});
    mHopCount = 0;
    mSinceHop = 0;
    mShift = 0.0;
    mHeldNote = -1;
    mHeldSeconds = 0.0;
    mDetectedPitch = 0.0;
    mTargetNote = 0.0;
    mStarted = false;
}

void LiveCorrector::analyze() {
    const int64_t end = mHistory.written;
    for (int i = 0; i < mWindow; ++i) {
        mWindowBuffer[(size_t)i] = mHistory.sampleAt(end - mWindow + i);
    }
    PitchEstimate estimate = mDetector.analyze(mWindowBuffer.data());

    double sumSquares = 0.0;
    for (float sample : mWindowBuffer) {
        sumSquares += (double)sample * (double)sample;
    }
    const float rmsDb = amplitudeToDecibels((float)std::sqrt(sumSquares / (double)mWindow));
    const bool voiced = estimate.valid && rmsDb >= mSettings.gateDb && estimate.confidence >= mSettings.sensitivity;
    const double hopSeconds = (double)mHop / mSampleRate;

    Hop hop;
    hop.index = ++mHopCount;
    if (voiced) {
        const double pitch = frequencyToMidiNoteFloat(estimate.frequencyHz);
        const double target = scale::nearestNote(pitch, mSettings.scaleMask);
        const int targetNote = (int)std::lround(target);
        mHeldSeconds = targetNote == mHeldNote ? mHeldSeconds + hopSeconds : 0.0;
        mHeldNote = targetNote;

        // Humanize leaves the first 100 ms of a note alone and reaches its
        // full slowdown after half a second.
        const double held = std::clamp((mHeldSeconds - 0.1) / 0.4, 0.0, 1.0);
        const double retuneSeconds = (mSettings.retuneMs + mSettings.humanize * kHumanizeMaxMs * held) / 1000.0;
        const double alpha = retuneSeconds <= 0.0 ? 1.0 : 1.0 - std::exp(-hopSeconds / retuneSeconds);
        mShift += alpha * ((target - pitch) - mShift);

        hop.pitch = (float)pitch;
        mDetectedPitch = pitch;
        mTargetNote = target;
    } else {
        mShift = 0.0;
        mHeldNote = -1;
        mHeldSeconds = 0.0;
        mDetectedPitch = 0.0;
        mTargetNote = 0.0;
    }
    hop.shift = mShift;
    mHops[(size_t)(hop.index % kHopHistory)] = hop;
}

/*
 Hop k analysed the window ending at k * hop, so its centre is at
 k * hop - window / 2. Returns the hop nearest `position` (or null when there
 is none yet) and the shift interpolated between that hop and its neighbour.
 */
const LiveCorrector::Hop* LiveCorrector::hopNear(int64_t position, double& shift) const {
    shift = 0.0;
    if (mHopCount == 0) {
        return nullptr;
    }
    const double exact = (double)(position + mWindow / 2) / (double)mHop;
    const int64_t oldest = std::max<int64_t>(1, mHopCount - kHopHistory + 1);
    const int64_t lower = std::clamp<int64_t>((int64_t)std::floor(exact), oldest, mHopCount);
    const int64_t upper = std::min<int64_t>(lower + 1, mHopCount);
    const Hop& a = mHops[(size_t)(lower % kHopHistory)];
    const Hop& b = mHops[(size_t)(upper % kHopHistory)];
    if (a.index != lower) {
        return nullptr;
    }
    const double fraction = std::clamp(exact - (double)lower, 0.0, 1.0);
    if (b.index == upper && a.pitch > 0.0f && b.pitch > 0.0f) {
        shift = a.shift + (b.shift - a.shift) * fraction;
    } else {
        shift = a.shift;
    }
    return fraction < 0.5 || b.index != upper ? &a : &b;
}

void LiveCorrector::process(const float* input, float* output, int frameCount, bool bypass) {
    frameCount = std::min(frameCount, mMaxFrames);
    if (frameCount <= 0) {
        return;
    }

    for (int i = 0; i < frameCount; ++i) {
        mHistory.data[(size_t)((uint64_t)mHistory.written & mHistory.mask)] = input[i];
        ++mHistory.written;
        if (++mSinceHop >= mHop) {
            mSinceHop = 0;
            if (!bypass) {
                analyze();
            }
        }
    }

    const int64_t blockEnd = mHistory.written - mLatency;
    const int64_t blockStart = blockEnd - frameCount;

    if (bypass) {
        for (int i = 0; i < frameCount; ++i) {
            output[i] = mHistory.sampleAt(blockStart + i);
        }
        mStarted = false;
        return;
    }

    if (!mStarted) {
        std::fill(mAccumulator.begin(), mAccumulator.end(), 0.0f);
        mNextMark = (double)blockStart;
        mPolarity = 0;
        mFormant = std::clamp(std::pow(2.0, mSettings.formantSemitones / 12.0), 0.5, 2.0);
        mStarted = true;
    }

    const auto accumulatorSize = (int64_t)mAccumulator.size();
    const double formantTarget = std::clamp(std::pow(2.0, mSettings.formantSemitones / 12.0), 0.5, 2.0);

    for (;;) {
        const double mark = mNextMark;
        const auto position = (int64_t)std::llround(mark);
        double shift = 0.0;
        const Hop* hop = hopNear(position, shift);
        const bool voiced = hop != nullptr && hop->pitch > 0.0f;

        const double analysisPeriod = voiced
            ? std::clamp(mSampleRate / midiToFrequency(hop->pitch), mMinPeriod, mMaxPeriod)
            : mUnvoicedPeriod;
        const int64_t half = std::max<int64_t>(1, std::llround(analysisPeriod));
        if (mark - (double)half >= (double)blockEnd) {
            break;
        }

        mFormant += (1.0 - std::exp(-analysisPeriod / (kGlideSeconds * mSampleRate))) * (formantTarget - mFormant);

        double synthesisPeriod = analysisPeriod;
        int64_t center = position;
        if (voiced) {
            synthesisPeriod = std::clamp(analysisPeriod / std::pow(2.0, shift / 12.0),
                                         analysisPeriod * 0.25, analysisPeriod * 4.0);
            center = psola::findPeak(mHistory, position - half / 2, position + half / 2, mPolarity);
        } else {
            mPolarity = 0;
        }

        // Overlapping Hann grains sum to analysis/synthesis period, so scale
        // by the inverse to keep the level steady.
        const auto gain = (float)(synthesisPeriod / analysisPeriod);
        psola::addGrain(mHistory, center, half, mFormant, gain, mAccumulator.data(), position - half - blockStart,
                        accumulatorSize);
        mNextMark += synthesisPeriod;
    }

    std::copy(mAccumulator.begin(), mAccumulator.begin() + frameCount, output);
    std::copy(mAccumulator.begin() + frameCount, mAccumulator.end(), mAccumulator.begin());
    std::fill(mAccumulator.end() - frameCount, mAccumulator.end(), 0.0f);
}
