#include "LiveCorrector.hpp"

#include <algorithm>
#include <cmath>

#include "HopAnalysis.hpp"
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
    for (Voice& voice : mVoices) {
        voice.accumulator.assign((size_t)maxFrames + (size_t)(2.0 * mMaxPeriod) + 16, 0.0f);
    }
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
    for (Voice& voice : mVoices) {
        voice.started = false;
    }
}

void LiveCorrector::analyze() {
    const int64_t end = mHistory.written;
    for (int i = 0; i < mWindow; ++i) {
        mWindowBuffer[(size_t)i] = mHistory.sampleAt(end - mWindow + i);
    }
    const tracing::HopResult result = tracing::analyze(mDetector, mWindowBuffer.data(), mWindow,
                                                       (float)mSettings.gateDb, (float)mSettings.sensitivity);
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
            target = scale::nearestNote(pitch, mSettings.scaleMask);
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
        for (int v = 0; v < kMaxHarmonies; ++v) {
            const int steps = mSettings.harmonySteps[(size_t)v];
            hop.harmony[(size_t)v] = steps == 0 ? 0.0f
                : (float)(scale::noteAtStep(targetNote, steps, mSettings.scaleMask) - targetNote);
        }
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
    process(input, output, nullptr, frameCount, bypass);
}

void LiveCorrector::process(const float* input, float* output, float* const* harmonyOutputs, int frameCount,
                            bool bypass) {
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
        for (int v = 0; v <= kMaxHarmonies; ++v) {
            mVoices[(size_t)v].started = false;
        }
        for (int v = 0; harmonyOutputs != nullptr && v < kMaxHarmonies; ++v) {
            if (harmonyOutputs[v] != nullptr) {
                std::fill(harmonyOutputs[v], harmonyOutputs[v] + frameCount, 0.0f);
            }
        }
        return;
    }

    synthesize(mVoices[0], -1, blockStart, frameCount, output);
    for (int v = 0; harmonyOutputs != nullptr && v < kMaxHarmonies; ++v) {
        float* harmonyOutput = harmonyOutputs[v];
        if (harmonyOutput == nullptr) {
            continue;
        }
        Voice& voice = mVoices[(size_t)v + 1];
        if (mSettings.harmonySteps[(size_t)v] == 0) {
            voice.started = false;
            std::fill(harmonyOutput, harmonyOutput + frameCount, 0.0f);
        } else {
            synthesize(voice, v, blockStart, frameCount, harmonyOutput);
        }
    }
}

/*
 One PSOLA pass: marks one target period apart, each taking a grain from
 the history at the matching time. `harmony` is -1 for the lead, else the
 harmony voice whose interval is added to the correction.
 */
void LiveCorrector::synthesize(Voice& voice, int harmony, int64_t blockStart, int frameCount, float* output) {
    const int64_t blockEnd = blockStart + frameCount;
    const double formantTarget = std::clamp(std::pow(2.0, mSettings.formantSemitones / 12.0), 0.5, 2.0);
    if (!voice.started) {
        std::fill(voice.accumulator.begin(), voice.accumulator.end(), 0.0f);
        voice.nextMark = (double)blockStart;
        voice.polarity = 0;
        voice.formant = formantTarget;
        voice.started = true;
    }

    const auto accumulatorSize = (int64_t)voice.accumulator.size();

    for (;;) {
        const double mark = voice.nextMark;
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

        voice.formant += (1.0 - std::exp(-analysisPeriod / (kGlideSeconds * mSampleRate))) * (formantTarget - voice.formant);

        double synthesisPeriod = analysisPeriod;
        int64_t center = position;
        // A harmony is silent where the voice is unvoiced: there's no note to
        // harmonise, and doubling breaths and consonants sounds wrong.
        float gain = 1.0f;
        if (voiced) {
            if (harmony >= 0) {
                shift += (double)hop->harmony[(size_t)harmony];
            }
            synthesisPeriod = std::clamp(analysisPeriod / std::pow(2.0, shift / 12.0),
                                         analysisPeriod * 0.25, analysisPeriod * 4.0);
            center = psola::findPeak(mHistory, position - half / 2, position + half / 2, voice.polarity);
        } else {
            voice.polarity = 0;
            gain = harmony >= 0 ? 0.0f : 1.0f;
        }

        // Overlapping Hann grains sum to analysis/synthesis period, so scale
        // by the inverse to keep the level steady.
        gain *= (float)(synthesisPeriod / analysisPeriod);
        if (gain > 0.0f) {
            psola::addGrain(mHistory, center, half, voice.formant, gain, voice.accumulator.data(),
                            position - half - blockStart, accumulatorSize);
        }
        voice.nextMark += synthesisPeriod;
    }

    std::copy(voice.accumulator.begin(), voice.accumulator.begin() + frameCount, output);
    std::copy(voice.accumulator.begin() + frameCount, voice.accumulator.end(), voice.accumulator.begin());
    std::fill(voice.accumulator.end() - frameCount, voice.accumulator.end(), 0.0f);
}
