#include "PsolaRenderer.hpp"

#include <algorithm>
#include <cmath>

#include "MidiMath.hpp"
#include "PsolaGrain.hpp"

void PsolaRenderer::prepare(double sampleRate, int maxFrames) {
    mSampleRate = sampleRate;
    mMaxFrames = maxFrames;
    mMaxPeriod = std::ceil(sampleRate / kMinFrequencyHz);
    mUnvoicedPeriod = std::round(sampleRate * 0.005);
    mAccumulator.assign((size_t)maxFrames + (size_t)(2.0 * mMaxPeriod) + 16, 0.0f);
    reset();
}

void PsolaRenderer::reset() {
    mStarted = false;
}

PsolaRenderer::Target PsolaRenderer::targetAt(const EditSnapshot& edits, double outputSeconds, float sungPitch) const {
    Target target;
    int index = edits.noteAt(outputSeconds);
    if (index < 0) {
        return target;
    }
    const TracerNoteData& note = edits.notes[(size_t)index];
    double roundedCenter = std::round(note.center);
    double shift = (note.pitch - roundedCenter) + note.centerAmount * (roundedCenter - note.center);
    if (sungPitch > 0.0f) {
        shift += note.driftAmount * (note.center - (double)sungPitch);
    }
    target.shiftSemitones = shift;
    target.gain = std::pow(10.0, note.gainDb / 20.0);
    target.formantRatio = std::clamp(std::pow(2.0, note.formantSemitones / 12.0), 0.5, 2.0);
    return target;
}

void PsolaRenderer::render(const TimelineAudio& audio, const EditSnapshot& edits, int64_t timelineStart,
                           int frameCount, const float* live, float* output) {
    frameCount = std::min(frameCount, mMaxFrames);
    if (frameCount <= 0) {
        return;
    }

    bool snapSmoothers = false;
    if (!mStarted || timelineStart != mExpectedStart) {
        // Playback started or jumped: begin a fresh mark train here.
        std::fill(mAccumulator.begin(), mAccumulator.end(), 0.0f);
        mNextMark = (double)timelineStart;
        mPolarity = 0;
        mStarted = true;
        snapSmoothers = true;
    }

    const int64_t blockEnd = timelineStart + frameCount;
    const auto accumulatorSize = (int64_t)mAccumulator.size();
    const double minPeriod = std::floor(mSampleRate / kMaxFrequencyHz);

    for (;;) {
        const double mark = mNextMark;
        const double outputSeconds = mark / mSampleRate;
        const double sourceSeconds = edits.sourceTime(outputSeconds);
        const double source = sourceSeconds * mSampleRate;
        const float sung = audio.curveAt((int64_t)source);
        const bool voiced = sung > 0.0f;

        const double analysisPeriod = voiced
            ? std::clamp(mSampleRate / midiToFrequency(sung), minPeriod, mMaxPeriod)
            : mUnvoicedPeriod;
        const int64_t half = std::max<int64_t>(1, std::llround(analysisPeriod));

        if (mark - (double)half >= (double)blockEnd) {
            break;
        }

        Target target = targetAt(edits, outputSeconds, sung);
        if (!voiced) {
            target.shiftSemitones = 0.0;
            mPolarity = 0;
        }

        if (snapSmoothers) {
            mShift = target.shiftSemitones;
            mGain = target.gain;
            mFormant = target.formantRatio;
            snapSmoothers = false;
        } else {
            double alpha = 1.0 - std::exp(-analysisPeriod / (kGlideSeconds * mSampleRate));
            mShift += alpha * (target.shiftSemitones - mShift);
            mGain += alpha * (target.gain - mGain);
            mFormant += alpha * (target.formantRatio - mFormant);
        }

        double synthesisPeriod = analysisPeriod;
        if (voiced) {
            synthesisPeriod = std::clamp(analysisPeriod / std::pow(2.0, mShift / 12.0),
                                         analysisPeriod * 0.25, analysisPeriod * 4.0);
        }

        const int64_t center = voiced
            ? psola::findPeak(audio, (int64_t)std::llround(source) - half / 2, (int64_t)std::llround(source) + half / 2, mPolarity)
            : (int64_t)std::llround(source);

        // Overlapping Hann grains sum to analysis/synthesis period, so scale
        // by the inverse to keep the level steady across pitch ratios.
        const float gain = (float)(synthesisPeriod / analysisPeriod * mGain);
        psola::addGrain(audio, center, half, mFormant, gain, mAccumulator.data(),
                        std::llround(mark) - half - timelineStart, accumulatorSize);

        mNextMark += synthesisPeriod;
    }

    // Recorded parts play the rendered audio; anything else passes through.
    constexpr int kCoverageStride = 16;
    bool covered = false;
    for (int i = 0; i < frameCount; ++i) {
        if (i % kCoverageStride == 0) {
            double seconds = (double)(timelineStart + i) / mSampleRate;
            covered = edits.regionContains(edits.sourceTime(seconds));
        }
        output[i] = covered ? mAccumulator[(size_t)i] : live[i];
    }

    std::copy(mAccumulator.begin() + frameCount, mAccumulator.end(), mAccumulator.begin());
    std::fill(mAccumulator.end() - frameCount, mAccumulator.end(), 0.0f);
    mExpectedStart = blockEnd;
}
