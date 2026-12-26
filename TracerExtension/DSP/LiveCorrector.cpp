#include "LiveCorrector.hpp"

#include <algorithm>
#include <cmath>

#include "HopAnalysis.hpp"
#include "KeyDetector.hpp"
#include "MidiMath.hpp"
#include "PsolaGrain.hpp"
#include "Scale.hpp"

void LiveCorrector::prepare(double sampleRate, int maxFrames, bool lowLatency) {
    mSampleRate = sampleRate;
    mMaxFrames = maxFrames;
    mLowLatency = lowLatency;
    mUnvoicedPeriod = std::round(sampleRate * 0.005);
    if (lowLatency) {
        // YIN needs two of the longest period in its window.
        mWindow = 2 * (int)std::ceil(sampleRate / kFastMinFrequencyHz);
        mHop = (int)std::lround(sampleRate * kFastHopSeconds);
        mLatency = (int)std::lround(sampleRate * kFastDelaySeconds);
        mStreaming.prepare(sampleRate, mLatency, mUnvoicedPeriod, std::ceil(sampleRate / 55.0));
    } else {
        mWindow = 1024;
        mHop = mWindow / 4;
        // Half a window to know the pitch at a mark, plus up to a two-period
        // formant-shifted grain past it.
        mLatency = mWindow + mWindow / 2;
    }
    mMaxPeriod = std::min((double)(mWindow / 2), std::ceil(sampleRate / 55.0));
    mMinPeriod = std::floor(sampleRate / 1500.0);

    mDetector.prepare(sampleRate, mWindow);
    mWindowBuffer.assign((size_t)mWindow, 0.0f);

    size_t historySize = 1;
    while (historySize < (size_t)(mLatency + mWindow + maxFrames + 1024)) {
        historySize *= 2;
    }
    mHistory.data.assign(historySize, 0.0f);
    mHistory.mask = historySize - 1;
    mAccumulator.assign((size_t)maxFrames + (size_t)(2.0 * mMaxPeriod) + 16, 0.0f);
    mLevel.prepare(sampleRate, mMaxPeriod);
    reset();
}

void LiveCorrector::reset() {
    std::fill(mHistory.data.begin(), mHistory.data.end(), 0.0f);
    mHistory.written = 0;
    mHops.fill(Hop{});
    mHopCount = 0;
    mSinceHop = 0;
    mVoice = {};
    mShift = 0.0;
    mHeldNote = -1;
    mHeldSeconds = 0.0;
    mDetectedPitch = 0.0;
    mTargetNote = 0.0;
    mKeyWeights.fill(0.0);
    mSinceKeyCheck = 0.0;
    mKeyCandidate = -1;
    mAutoKey.store(-1, std::memory_order_relaxed);
    mStarted = false;
}

void LiveCorrector::analyze() {
    const int64_t end = mHistory.written;
    for (int i = 0; i < mWindow; ++i) {
        mWindowBuffer[(size_t)i] = mHistory.sampleAt(end - mWindow + i);
    }
    const tracing::HopResult result = tracing::analyze(mDetector, mWindowBuffer.data(), mWindow,
                                                       (float)mSettings.gateDb, (float)mSettings.sensitivity,
                                                       0, 127, mSettings.voice);
    const bool voiced = result.gatesPassed;
    const double hopSeconds = (double)mHop / mSampleRate;

    Hop hop;
    hop.index = ++mHopCount;
    if (voiced) {
        const double pitch = result.pitch;
        double target = pitch;
        if (mSettings.midiNote >= 0) {
            target = (double)mSettings.midiNote;
        } else if (!mSettings.passThrough) {
            if (mSettings.autoKey) {
                updateAutoKey(pitch, hopSeconds);
            }
            target = scale::nearestNote(pitch, currentScaleMask());
        }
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

uint16_t LiveCorrector::currentScaleMask() {
    if (!mSettings.autoKey) {
        return mSettings.scaleMask;
    }
    const int key = mAutoKey.load(std::memory_order_relaxed);
    return key < 0 ? scale::kAllNotes : scale::pitchClassMask(key % 12, key >= 12 ? scale::Minor : scale::Major, 0);
}

void LiveCorrector::updateAutoKey(double pitch, double hopSeconds) {
    const double keep = std::exp(-hopSeconds / kAutoKeyMemorySeconds);
    double total = 0.0;
    for (double& weight : mKeyWeights) {
        weight *= keep;
        total += weight;
    }
    const int pitchClass = (int)(((std::lround(pitch) % 12) + 12) % 12);
    mKeyWeights[(size_t)pitchClass] += hopSeconds;
    total += hopSeconds;

    mSinceKeyCheck += hopSeconds;
    if (mSinceKeyCheck < kAutoKeyCheckSeconds || total < kAutoKeyMinimumSeconds) {
        return;
    }
    mSinceKeyCheck = 0.0;
    const keydetect::Key key = keydetect::detect(mKeyWeights.data());
    const int guess = key.tonic < 0 ? -1 : key.tonic + (key.minor ? 12 : 0);
    // A new key has to come up twice running, so one odd note can't flip it.
    if (guess >= 0 && guess == mKeyCandidate) {
        mAutoKey.store(guess, std::memory_order_relaxed);
    }
    mKeyCandidate = guess;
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

double LiveCorrector::formantRatio() const {
    return std::clamp(std::pow(2.0, mSettings.formantSemitones / 12.0), 0.5, 2.0);
}

void LiveCorrector::pushInput(float sample, bool analyzing) {
    mHistory.data[(size_t)((uint64_t)mHistory.written & mHistory.mask)] = sample;
    ++mHistory.written;
    if (++mSinceHop >= mHop) {
        mSinceHop = 0;
        if (analyzing) {
            analyze();
        }
    }
}

// Sample by sample, so the result doesn't depend on the host's buffer size.
void LiveCorrector::processFast(const float* input, float* output, int frameCount) {
    if (!mStarted) {
        mStreaming.reset();
        mFormant = formantRatio();
        mStarted = true;
    }
    const double formantTarget = formantRatio();
    const double glide = 1.0 - std::exp(-1.0 / (kGlideSeconds * mSampleRate));
    for (int i = 0; i < frameCount; ++i) {
        const int64_t hopsBefore = mHopCount;
        pushInput(input[i], true);
        mFormant += glide * (formantTarget - mFormant);
        if (mHopCount != hopsBefore) {
            const Hop& hop = mHops[(size_t)(mHopCount % kHopHistory)];
            const bool voiced = hop.pitch > 0.0f;
            mVoice.period = voiced ? std::clamp(mSampleRate / midiToFrequency(hop.pitch), mMinPeriod, mMaxPeriod) : 0.0;
            mVoice.ratio = std::pow(2.0, hop.shift / 12.0);
        }
        mVoice.formant = mFormant;
        output[i] = mStreaming.render(mHistory, mHistory.written - 1 - mLatency, mVoice);
    }
}

void LiveCorrector::process(const float* input, float* output, int frameCount, bool bypass) {
    frameCount = std::min(frameCount, mMaxFrames);
    if (frameCount <= 0) {
        return;
    }

    if (mLowLatency && !bypass) {
        processFast(input, output, frameCount);
        return;
    }

    for (int i = 0; i < frameCount; ++i) {
        pushInput(input[i], !bypass);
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
        mAligner.unlock();
        mLevel.reset();
        mFormant = formantRatio();
        mStarted = true;
    }

    const auto accumulatorSize = (int64_t)mAccumulator.size();
    const double formantTarget = formantRatio();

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
        double center = mark;
        if (voiced) {
            synthesisPeriod = std::clamp(analysisPeriod / std::pow(2.0, shift / 12.0),
                                         analysisPeriod * 0.25, analysisPeriod * 4.0);
            center = mAligner.place(mHistory, mark, analysisPeriod);
        } else {
            mAligner.unlock();
        }

        // Overlapping Hann grains sum to analysis/synthesis period, so scale
        // by the inverse to keep the level steady.
        const float level = voiced ? mLevel.voiced(mHistory, center, half, mFormant, synthesisPeriod)
                                   : mLevel.unvoiced(analysisPeriod);
        const float gain = (float)(synthesisPeriod / analysisPeriod) * level;
        psola::addGrain(mHistory, center, half, mFormant, gain, mAccumulator.data(), mark - (double)blockStart,
                        accumulatorSize);
        mNextMark += synthesisPeriod;
    }

    std::copy(mAccumulator.begin(), mAccumulator.begin() + frameCount, output);
    std::copy(mAccumulator.begin() + frameCount, mAccumulator.end(), mAccumulator.begin());
    std::fill(mAccumulator.end() - frameCount, mAccumulator.end(), 0.0f);
}
