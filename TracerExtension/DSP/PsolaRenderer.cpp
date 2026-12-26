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
    mLevel.prepare(sampleRate, mMaxPeriod);
    reset();
}

void PsolaRenderer::reset() {
    mStarted = false;
}

/*
 The sung pitch with vibrato averaged out: a triangle-weighted mean of the
 voiced curve over kSlowSeconds either side, kept inside the note's own sung
 range so the notes around it don't pull it.
 */
double PsolaRenderer::slowPitch(const TimelineAudio& audio, const TracerNoteData& note, double sourceSample,
                                float sungPitch) const {
    const int64_t hop = TimelineAudio::kHopSize;
    const auto center = (int64_t)std::llround(sourceSample) / hop;
    const auto reach = std::max<int64_t>(1, (int64_t)std::llround(kSlowSeconds * mSampleRate / (double)hop));
    const auto first = std::max(center - reach, (int64_t)std::ceil(note.sourceStart * mSampleRate / (double)hop));
    const auto last = std::min(center + reach, (int64_t)std::floor(note.sourceEnd * mSampleRate / (double)hop));
    double sum = 0.0, weights = 0.0;
    for (int64_t index = first; index <= last; ++index) {
        const float pitch = audio.curveAtHop(index);
        if (pitch > 0.0f) {
            const double weight = (double)(reach + 1 - std::llabs(index - center));
            sum += weight * (double)(pitch + note.octaveOffset);
            weights += weight;
        }
    }
    return weights > 0.0 ? sum / weights : (double)sungPitch;
}

PsolaRenderer::Target PsolaRenderer::targetAt(const TimelineAudio& audio, const EditSnapshot& edits,
                                              double outputSeconds, double sourceSample, float sungPitch) const {
    Target target;
    int index = edits.noteAt(outputSeconds);
    if (index < 0) {
        return target;
    }
    const TracerNoteData& note = edits.notes[(size_t)index];
    double roundedCenter = std::round(note.center);
    double shift = (note.pitch - roundedCenter) + note.centerAmount * (roundedCenter - note.center);
    const double sourceLength = note.sourceEnd - note.sourceStart;
    const double fraction = sourceLength > 0.0 ? (sourceSample / mSampleRate - note.sourceStart) / sourceLength : 0.0;
    const float drawn = edits.drawnAt(note, fraction);
    if (sungPitch > 0.0f && drawn != kUndrawn) {
        // A drawn curve is the pitch itself: ease towards it from the slow
        // part and cancel the sung vibrato outright.
        const double slow = slowPitch(audio, note, sourceSample, sungPitch);
        shift = note.pitch + (double)drawn - slow;
        target.vibratoShift = slow - (double)sungPitch;
    } else if (sungPitch > 0.0f) {
        const bool shapesPitch = note.driftAmount > 0.0f || note.vibratoAmount != 1.0f;
        const double slow = shapesPitch ? slowPitch(audio, note, sourceSample, sungPitch) : (double)sungPitch;
        shift += note.driftAmount * (note.center - slow);
        target.vibratoShift = ((double)note.vibratoAmount - 1.0) * ((double)sungPitch - slow);
    }
    target.shiftSemitones = shift;
    target.gain = std::pow(10.0, note.gainDb / 20.0);
    target.formantRatio = std::clamp(std::pow(2.0, note.formantSemitones / 12.0), 0.5, 2.0);
    // Through the note's Transition the easing reaches ~95% of the way.
    if (outputSeconds - note.start < (double)note.transitionSeconds) {
        target.glideSeconds = std::max(0.001, (double)note.transitionSeconds / 3.0);
    }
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
        mAligner.unlock();
        mLevel.reset();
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
        const int noteIndex = edits.noteAt(outputSeconds);
        const float octaveOffset = noteIndex < 0 ? 0.0f : edits.notes[(size_t)noteIndex].octaveOffset;
        const auto sungAt = [&](double sample) {
            const float pitch = audio.pitchAt(sample);
            return pitch > 0.0f ? pitch + octaveOffset : 0.0f;
        };
        float sung = sungAt(source);
        const bool voiced = sung > 0.0f;
        const auto periodOf = [&](float pitch) {
            return std::clamp(mSampleRate / midiToFrequency(pitch), minPeriod, mMaxPeriod);
        };
        if (voiced) {
            // This mark's period lasts until the next mark, so it takes the
            // pitch half way there. The pitch at the mark itself lags a slide.
            const float ahead = sungAt(source + periodOf(sung) / 2.0);
            if (ahead > 0.0f && std::fabs(ahead - sung) <= TimelineAudio::kLargestSlide) {
                sung = ahead;
            }
        }
        const double analysisPeriod = voiced ? periodOf(sung) : mUnvoicedPeriod;
        const int64_t half = std::max<int64_t>(1, std::llround(analysisPeriod));

        if (mark - (double)half >= (double)blockEnd) {
            break;
        }

        Target target = targetAt(audio, edits, outputSeconds, source, sung);
        if (!voiced) {
            // The shift keeps easing to the note's tuning through a consonant,
            // so the vowel after it starts in tune. Unvoiced grains ignore it.
            target.vibratoShift = 0.0;
            mAligner.unlock();
        }

        if (snapSmoothers) {
            mShift = target.shiftSemitones;
            mGain = target.gain;
            mFormant = target.formantRatio;
            snapSmoothers = false;
        } else {
            double alpha = 1.0 - std::exp(-analysisPeriod / (kGlideSeconds * mSampleRate));
            double shiftAlpha = 1.0 - std::exp(-analysisPeriod / (target.glideSeconds * mSampleRate));
            mShift += shiftAlpha * (target.shiftSemitones - mShift);
            mGain += alpha * (target.gain - mGain);
            mFormant += alpha * (target.formantRatio - mFormant);
        }

        double synthesisPeriod = analysisPeriod;
        if (voiced) {
            synthesisPeriod = std::clamp(analysisPeriod / std::pow(2.0, (mShift + target.vibratoShift) / 12.0),
                                         analysisPeriod * 0.25, analysisPeriod * 4.0);
        }

        const double center = voiced ? mAligner.place(audio, source, analysisPeriod) : source;

        // Overlapping Hann grains sum to analysis/synthesis period, so scale
        // by the inverse to keep the level steady across pitch ratios.
        const float level = voiced ? mLevel.voiced(audio, center, half, mFormant, synthesisPeriod)
                                   : mLevel.unvoiced(analysisPeriod);
        const float gain = (float)(synthesisPeriod / analysisPeriod * mGain) * level;
        psola::addGrain(audio, center, half, mFormant, gain, mAccumulator.data(),
                        mark - (double)timelineStart, accumulatorSize);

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
