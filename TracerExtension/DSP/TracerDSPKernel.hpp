#pragma once

#include <AudioToolbox/AudioToolbox.h>
#include <CoreMIDI/CoreMIDI.h>

#include <algorithm>
#include <array>
#include <cassert>
#include <cmath>
#include <memory>
#include <span>
#include <vector>

#include "Biquad.hpp"
#include "EditModel.hpp"
#include "HeldNotes.hpp"
#include "HopAnalysis.hpp"
#include "KeyDetector.hpp"
#include "LiveCorrector.hpp"
#include "MidiMath.hpp"
#include "NoteStateMachine.hpp"
#include "NoteTracer.hpp"
#include "OfflineTracer.hpp"
#include "PassAudio.hpp"
#include "PsolaRenderer.hpp"
#include "Quantize.hpp"
#include "Resampler.hpp"
#include "Scale.hpp"
#include "TimelineAudio.hpp"
#include "TracerParameterAddresses.h"
#include "YinPitchDetector.hpp"

inline int nextPowerOfTwo(int value) {
    int power = 1;
    while (power < value) {
        power *= 2;
    }
    return power;
}

// Simple power-of-two circular history buffer. write() and copyLatestWindow()
// are the only operations used from the render thread; both are O(n), no
// allocation.
class AnalysisRingBuffer {
public:
    void prepare(int capacity) {
        mData.assign(capacity, 0.0f);
        mMask = (uint32_t)(capacity - 1);
        mWriteIndex = 0;
    }

    void write(const float* samples, int count) {
        for (int i = 0; i < count; ++i) {
            mData[mWriteIndex & mMask] = samples[i];
            ++mWriteIndex;
        }
    }

    void copyLatestWindow(float* out, int windowSize) const {
        uint32_t start = mWriteIndex - (uint32_t)windowSize;
        for (int i = 0; i < windowSize; ++i) {
            out[i] = mData[(start + (uint32_t)i) & mMask];
        }
    }

private:
    std::vector<float> mData;
    uint32_t mMask = 0;
    uint32_t mWriteIndex = 0;
};

/*
 Everything the render thread shares with the main thread: the recorded
 audio and pitch curve, the published note edits, the trace events going
 back, and a few positions for the UI. Kept behind a shared_ptr so the kernel
 itself stays copyable for Swift (atomics are not).
 */
struct TracerEditorState {
    TimelineAudio audio;
    SnapshotExchange edits;
    NoteTracer::EventQueue events;
    PassAudio passAudio;
    std::atomic<double> playheadSeconds{0.0};
    std::atomic<double> recordHeadSeconds{0.0};
    std::atomic<bool> recording{false};
    std::atomic<bool> transportMoving{false};
    std::atomic<bool> droppedAudio{false};
    std::atomic<double> tempo{120.0};
    // The host's time signature, and where its bars start, in quarter-note
    // beats from the timeline's zero (0 when bar 1 starts there).
    std::atomic<double> timeSignatureTop{4.0};
    std::atomic<int> timeSignatureBottom{4};
    std::atomic<double> barPhaseBeats{0.0};
    // The host's loop in quarter-note beats; empty when it's off or the host
    // doesn't say.
    std::atomic<double> loopStartBeats{0.0};
    std::atomic<double> loopEndBeats{0.0};

    // What the host told the last render cycle, for the editor's diagnostic
    // log (com.tracer.Tracer.TracerExtension, category "host").
    struct HostReport {
        std::atomic<int32_t> blocks{0};      // bit 0: transport state, bit 1: musical context
        std::atomic<int32_t> transportFlags{-1}; // -1: no answer
        std::atomic<double> position{0.0};
        std::atomic<double> beat{-1.0};      // -1: no answer
        std::atomic<int32_t> mode{0};
        std::atomic<bool> bypassed{false};
        std::atomic<float> inputPeak{0.0f};
        std::atomic<uint64_t> cycles{0};
        std::atomic<uint64_t> takeStarts{0};
    } host;
};

/*
 TracerDSPKernel
 As a non-ObjC class, this is safe to use from the render thread.

 Three modes:
 - Record: passes audio through, emits MIDI for the detected monophonic
   pitch (as before), and while the host transport runs, records the audio,
   its pitch curve and the traced notes on the host timeline.
 - Play: while the transport runs, replaces the recorded parts of the
   timeline with the recording re-rendered through the person's note edits
   (PsolaRenderer), and plays the edited notes as MIDI.
 - Live: corrects the incoming vocal in real time to the chosen key and
   scale (LiveCorrector), Auto-Tune style, at a fixed latency the AU reports
   to the host. Record and Play have no latency.
 */
class TracerDSPKernel {
public:
    static constexpr int kWindowSize = tracing::kWindowSize;
    static constexpr int kHopSize = TimelineAudio::kHopSize;
    static constexpr int kConfirmHops = tracing::kConfirmHops;

    enum Mode { ModeRecord = 0, ModePlay = 1, ModeLive = 2 };

    TracerDSPKernel() : mEditor(std::make_shared<TracerEditorState>()) {
        mNoteTracer.setQueue(&mEditor->events);
    }

    void initialize(int inputChannelCount, int outputChannelCount, double inSampleRate) {
        mSampleRate = inSampleRate;

        int minimumCapacity = 2 * (int)std::max<AUAudioFrameCount>(mMaxFramesToRender, kHopSize);
        int capacity = std::max(2048, nextPowerOfTwo(minimumCapacity));
        mRingBuffer.prepare(capacity);
        mAnalysisWindow.assign(kWindowSize, 0.0f);
        mSamplesSinceLastHop = 0;

        mPitchDetector.prepare(inSampleRate, kWindowSize);
        mNoteStateMachine.reset();
        mRenderer.prepare(inSampleRate, (int)std::max<AUAudioFrameCount>(mMaxFramesToRender, 4096));
        // Both live correctors are prepared up front so switching the
        // low-latency setting never allocates on the render thread.
        mLive.prepare(inSampleRate, (int)std::max<AUAudioFrameCount>(mMaxFramesToRender, 4096), false);
        mLiveLowLatency.prepare(inSampleRate, (int)std::max<AUAudioFrameCount>(mMaxFramesToRender, 4096), true);
        mLiveRunning = nullptr;
        mSegmentOpen = false;
        mPlayingNote = -1;

        mMeterNote = 0.0f;
        mMeterFrequency = 0.0f;
        mMeterNoteActive = 0.0f;
        mMeterInputDb = -120.0f;
        mFiltersDirty = true;
        for (Biquad& filter : mInputFilters) filter.reset();
    }

    void deInitialize() {}

    // MARK: - Bypass
    bool isBypassed() const { return mBypassed; }
    void setBypass(bool shouldBypass) { mBypassed = shouldBypass; }

    // MARK: - Parameter Getter / Setter
    void setParameter(AUParameterAddress address, AUValue value) {
        switch (address) {
            case TracerParameterAddress::gateThreshold:
                mGateThresholdDb = value;
                break;
            case TracerParameterAddress::sensitivity:
                mSensitivity = value;
                break;
            case TracerParameterAddress::pitchBendEnable:
                mPitchBendEnable = value >= 0.5f;
                break;
            case TracerParameterAddress::mode:
                mMode = (Mode)std::clamp((int)std::lround(value), (int)ModeRecord, (int)ModeLive);
                break;
            case TracerParameterAddress::liveKey:
                mLiveKey = std::clamp((int)std::lround(value), 0, 11);
                break;
            case TracerParameterAddress::liveScale:
                mLiveScale = std::clamp((int)std::lround(value), 0, (int)scale::kScaleTypeCount - 1);
                break;
            case TracerParameterAddress::retuneSpeed:
                mLiveSettings.retuneMs = std::max(0.0f, value);
                break;
            case TracerParameterAddress::humanize:
                mLiveSettings.humanize = std::clamp(value / 100.0f, 0.0f, 1.0f);
                break;
            case TracerParameterAddress::formant:
                mLiveSettings.formantSemitones = value;
                break;
            case TracerParameterAddress::lowLatency:
                mLowLatency = value >= 0.5f;
                break;
            case TracerParameterAddress::midiFallback:
                mPassThrough = value >= 0.5f;
                break;
            case TracerParameterAddress::inputLowCut:
                mLowCutHz = value;
                mFiltersDirty = true;
                break;
            case TracerParameterAddress::inputHighCut:
                mHighCutHz = value;
                mFiltersDirty = true;
                break;
            case TracerParameterAddress::lowestNote:
                mLowestNote = (int)std::lround(value);
                break;
            case TracerParameterAddress::highestNote:
                mHighestNote = (int)std::lround(value);
                break;
            // Half a semitone past each end still counts as that note.
            case TracerParameterAddress::voiceLowest:
                mLiveSettings.voice.lowest = value - 0.5;
                break;
            case TracerParameterAddress::voiceHighest:
                mLiveSettings.voice.highest = value + 0.5;
                break;
            case TracerParameterAddress::keepNotes:
                mKeepNotes = value >= 0.5f;
                break;
            case TracerParameterAddress::noteSplit:
                mNoteSplit = value;
                break;
            case TracerParameterAddress::minimumNote:
                mMinimumNoteMs = value;
                break;
            case TracerParameterAddress::joinGaps:
                mJoinGapsMs = value;
                break;
            default:
                if (int pitchClass = scaleNoteIndex(address); pitchClass >= 0) {
                    const auto bit = (uint16_t)(1u << pitchClass);
                    mCustomScale = value >= 0.5f ? (uint16_t)(mCustomScale | bit) : (uint16_t)(mCustomScale & ~bit);
                }
                break;
        }
    }

    AUValue getParameter(AUParameterAddress address) {
        switch (address) {
            case TracerParameterAddress::gateThreshold:
                return (AUValue)mGateThresholdDb;
            case TracerParameterAddress::sensitivity:
                return (AUValue)mSensitivity;
            case TracerParameterAddress::pitchBendEnable:
                return mPitchBendEnable ? 1.0f : 0.0f;
            case TracerParameterAddress::mode:
                return (AUValue)mMode;
            case TracerParameterAddress::detectedNote:
                return mMeterNote;
            case TracerParameterAddress::detectedFrequency:
                return mMeterFrequency;
            case TracerParameterAddress::noteActive:
                return mMeterNoteActive;
            case TracerParameterAddress::liveKey:
                return (AUValue)mLiveKey;
            case TracerParameterAddress::liveScale:
                return (AUValue)mLiveScale;
            case TracerParameterAddress::retuneSpeed:
                return (AUValue)mLiveSettings.retuneMs;
            case TracerParameterAddress::humanize:
                return (AUValue)(mLiveSettings.humanize * 100.0);
            case TracerParameterAddress::formant:
                return (AUValue)mLiveSettings.formantSemitones;
            case TracerParameterAddress::lowLatency:
                return mLowLatency ? 1.0f : 0.0f;
            case TracerParameterAddress::midiFallback:
                return mPassThrough ? 1.0f : 0.0f;
            case TracerParameterAddress::inputLowCut:
                return mLowCutHz;
            case TracerParameterAddress::inputHighCut:
                return mHighCutHz;
            case TracerParameterAddress::lowestNote:
                return (AUValue)mLowestNote;
            case TracerParameterAddress::highestNote:
                return (AUValue)mHighestNote;
            case TracerParameterAddress::inputLevel:
                return mMeterInputDb;
            case TracerParameterAddress::voiceLowest:
                return (AUValue)(mLiveSettings.voice.lowest + 0.5);
            case TracerParameterAddress::voiceHighest:
                return (AUValue)(mLiveSettings.voice.highest - 0.5);
            case TracerParameterAddress::keepNotes:
                return mKeepNotes ? 1.0f : 0.0f;
            case TracerParameterAddress::noteSplit:
                return mNoteSplit;
            case TracerParameterAddress::minimumNote:
                return mMinimumNoteMs;
            case TracerParameterAddress::joinGaps:
                return mJoinGapsMs;
            default:
                if (int pitchClass = scaleNoteIndex(address); pitchClass >= 0) {
                    return (mCustomScale >> pitchClass) & 1u ? 1.0f : 0.0f;
                }
                return 0.f;
        }
    }

    // The scale-note parameters are 12 consecutive addresses, C first.
    static int scaleNoteIndex(AUParameterAddress address) {
        const auto first = (AUParameterAddress)TracerParameterAddress::scaleNoteC;
        return address >= first && address < first + 12 ? (int)(address - first) : -1;
    }

    // The pitch classes (bit 0 = C) a key and scale allow, for the UI's
    // note row. Custom uses the scale-note parameters.
    uint16_t scalePitchClasses(int32_t key, int32_t scaleType) const {
        return scale::pitchClassMask(key, scaleType, mCustomScale);
    }

    // The keys chosen notes (bit 0 = C) belong to, for naming a Custom
    // scale: up to `maxCount` of tonic + 16 * scale type (see Scale.hpp).
    int32_t matchKeys(uint16_t mask, int32_t* out, int32_t maxCount) const {
        int keys[12];
        const int count = scale::matchKeys(mask, keys, std::min(maxCount, 12));
        for (int i = 0; i < count; ++i) out[i] = keys[i];
        return count;
    }

    // The allowed note nearest a pitch, for snapping notes to a key.
    double nearestNote(double pitch, uint16_t mask) const { return scale::nearestNote(pitch, mask); }

    // The key that best fits 12 pitch-class weights (bit 0 = C): the tonic,
    // plus 12 when it's minor; -1 when there's nothing to go on.
    int32_t detectKey(const double* weights) const {
        const keydetect::Key key = keydetect::detect(weights);
        return key.tonic < 0 ? -1 : key.tonic + (key.minor ? 12 : 0);
    }

    // Where a note lands when quantized to `division` notes at the host
    // tempo (see Quantize.hpp).
    QuantizedSpan quantizeNote(double start, double end, int32_t division, double amount, bool keepLength,
                               double minimumLength) const {
        return quantizeSpan(start, end, quantizeGridSeconds(hostTempo(), division), amount, keepLength, minimumLength);
    }

    // The grid line nearest `seconds`, for snapping drags.
    double snapTime(double seconds, int32_t division) const {
        return snapToGrid(seconds, quantizeGridSeconds(hostTempo(), division));
    }

    // The key Live mode's Auto scale has settled on (tonic, plus 12 when
    // minor), or -1. For the UI; safe from the main thread.
    int32_t liveAutoKey() const { return (mLowLatency ? mLiveLowLatency : mLive).autoKey(); }

    // Samples of delay the current mode adds; the AU reports it to the host.
    int32_t latencySamples() const {
        if (mMode != ModeLive) {
            return 0;
        }
        return (mLowLatency ? mLiveLowLatency : mLive).latencySamples();
    }

    // MARK: - Max Frames
    AUAudioFrameCount maximumFramesToRender() const { return mMaxFramesToRender; }
    void setMaximumFramesToRender(const AUAudioFrameCount& maxFrames) { mMaxFramesToRender = maxFrames; }

    // MARK: - MIDI Output
    void setMIDIOutputEventBlock(AUMIDIOutputEventBlock midiOutBlock) { mMIDIOutputEventBlock = midiOutBlock; }

    // MARK: - Host transport
    void setTransportStateBlock(AUHostTransportStateBlock block) { mTransportStateBlock = block; }
    void setMusicalContextBlock(AUHostMusicalContextBlock block) { mMusicalContextBlock = block; }

    /*
     Called once at the top of every render cycle: reads where the host
     transport is, so process() can place each sample on the timeline. With
     no transport (a plain AVAudioEngine), the timeline free-runs.
     */
    void beginRenderCycle(AUEventSampleTime sampleTime, AUAudioFrameCount frameCount) {
        mCycleSampleTime = sampleTime;
        double tempo = 0.0, beat = 0.0, top = 0.0, downbeat = 0.0;
        NSInteger bottom = 0;
        const bool haveBeat = mMusicalContextBlock &&
                              mMusicalContextBlock(&tempo, &top, &bottom, &beat, nullptr, &downbeat) && tempo > 0.0;
        if (haveBeat) {
            mEditor->tempo.store(tempo, std::memory_order_relaxed);
            if (top > 0.0 && bottom > 0) {
                mEditor->timeSignatureTop.store(top, std::memory_order_relaxed);
                mEditor->timeSignatureBottom.store((int)bottom, std::memory_order_relaxed);
                const double barBeats = top * 4.0 / (double)bottom;
                double phase = std::fmod(downbeat, barBeats);
                if (phase < 0.0) phase += barBeats;
                if (phase > barBeats - 1.0e-6) phase = 0.0;
                mEditor->barPhaseBeats.store(phase, std::memory_order_relaxed);
            }
        }

        AUHostTransportStateFlags flags = 0;
        double position = 0.0, cycleStart = 0.0, cycleEnd = 0.0;
        const bool haveTransport = mTransportStateBlock && mTransportStateBlock(&flags, &position, &cycleStart, &cycleEnd);
        if (haveTransport) {
            const int64_t hostTimeline = (int64_t)std::llround(position);
            const bool wasMoving = mTransportMoving;
            mTransportMoving = (flags & AUHostTransportStateMoving) != 0;
            // A host that says it's moving but repeats last cycle's position
            // hasn't updated it yet: carry on from where that cycle ended.
            // Not when play has just started: it starts where it was stopped.
            const bool stuck = wasMoving && mTransportMoving && mHaveHostTimeline && hostTimeline == mLastHostTimeline;
            mCycleTimeline = stuck ? mLastCycleEnd : hostTimeline;
            mHaveHostTimeline = true;
            mLastHostTimeline = hostTimeline;
        } else if (haveBeat) {
            // A host that gives the beat but not the transport state: it's
            // moving while the beat advances, and the beat says where.
            mCycleTimeline = (int64_t)std::llround(beat * 60.0 / tempo * mSampleRate);
            mTransportMoving = mHaveLastBeat && beat != mLastBeat;
        } else if (mTransportStateBlock || mMusicalContextBlock) {
            mTransportMoving = false;
        } else {
            mCycleTimeline = mFreeRunTimeline;
            mFreeRunTimeline += frameCount;
            mTransportMoving = true;
        }
        const bool looping = haveTransport && (flags & AUHostTransportStateCycling) != 0;
        mEditor->loopStartBeats.store(looping ? cycleStart : 0.0, std::memory_order_relaxed);
        mEditor->loopEndBeats.store(looping ? cycleEnd : 0.0, std::memory_order_relaxed);
        auto& host = mEditor->host;
        host.blocks.store((mTransportStateBlock ? 1 : 0) | (mMusicalContextBlock ? 2 : 0), std::memory_order_relaxed);
        host.transportFlags.store(haveTransport ? (int32_t)flags : -1, std::memory_order_relaxed);
        host.position.store(position, std::memory_order_relaxed);
        host.beat.store(haveBeat ? beat : -1.0, std::memory_order_relaxed);
        host.cycles.fetch_add(1, std::memory_order_relaxed);
        mHaveLastBeat = haveBeat;
        mLastBeat = beat;
        mLastCycleEnd = mCycleTimeline + (int64_t)frameCount;
        mEditor->transportMoving.store(mTransportMoving, std::memory_order_relaxed);
        mEditor->playheadSeconds.store((double)mCycleTimeline / mSampleRate, std::memory_order_relaxed);
    }

    // MARK: - Editor (main thread)

    // Publishes the edited notes and recorded regions to the render thread.
    // `drawn` holds every note's drawn curve, which the notes index into.
    // `kept` is what a pass that keeps notes mustn't record over (sorted, non-overlapping).
    void publishEdits(const TracerNoteData* notes, int32_t noteCount,
                      const TracerRegionData* regions, int32_t regionCount,
                      const float* drawn, int32_t drawnCount,
                      const TracerRegionData* kept, int32_t keptCount) {
        EditSnapshot& snapshot = mEditor->edits.back();
        noteCount = std::clamp<int32_t>(noteCount, 0, EditSnapshot::kMaxNotes);
        regionCount = std::clamp<int32_t>(regionCount, 0, EditSnapshot::kMaxRegions);
        drawnCount = std::clamp<int32_t>(drawnCount, 0, EditSnapshot::kMaxDrawn);
        std::copy(notes, notes + noteCount, snapshot.notes.begin());
        std::copy(regions, regions + regionCount, snapshot.regions.begin());
        keptCount = std::clamp<int32_t>(keptCount, 0, EditSnapshot::kMaxKept);
        std::copy(kept, kept + keptCount, snapshot.kept.begin());
        snapshot.keptCount = keptCount;
        if (drawn != nullptr) {
            std::copy(drawn, drawn + drawnCount, snapshot.drawn.begin());
        }
        // Curves that didn't fit are dropped rather than read past the end.
        for (int32_t i = 0; i < noteCount; ++i) {
            TracerNoteData& note = snapshot.notes[(size_t)i];
            if (note.drawnOffset < 0 || note.drawnCount < 0 || note.drawnOffset + note.drawnCount > drawnCount) {
                note.drawnOffset = 0;
                note.drawnCount = 0;
            }
        }
        auto first = snapshot.notes.begin();
        std::sort(first, first + noteCount, [](const TracerNoteData& a, const TracerNoteData& b) {
            return a.start < b.start;
        });
        // Playback needs non-overlapping notes; a note that runs into the
        // next one is cut where the next one starts.
        for (int32_t i = 0; i + 1 < noteCount; ++i) {
            snapshot.notes[(size_t)i].end = std::min(snapshot.notes[(size_t)i].end, snapshot.notes[(size_t)i + 1].start);
        }
        snapshot.noteCount = noteCount;
        snapshot.regionCount = regionCount;
        mEditor->edits.publish();
    }

    // What each pass sang, block by block: next, then read its samples (PassAudio.hpp).
    bool nextPassAudio(PassAudioBlock& block) { return mEditor->passAudio.next(block); }
    void readPassAudio(float* out, int64_t count) { mEditor->passAudio.read(out, count); }

    bool popTraceEvent(TraceEvent& event) { return mEditor->events.pop(event); }

    double playheadSeconds() const { return mEditor->playheadSeconds.load(std::memory_order_relaxed); }
    double recordHeadSeconds() const { return mEditor->recordHeadSeconds.load(std::memory_order_relaxed); }
    // The host report, read by the editor on the main thread for its diagnostic log.
    float takeInputPeak() const { return mEditor->host.inputPeak.exchange(0.0f, std::memory_order_relaxed); }
    int32_t hostBlocks() const { return mEditor->host.blocks.load(std::memory_order_relaxed); }
    int32_t hostTransportFlags() const { return mEditor->host.transportFlags.load(std::memory_order_relaxed); }
    double hostPosition() const { return mEditor->host.position.load(std::memory_order_relaxed); }
    double hostBeat() const { return mEditor->host.beat.load(std::memory_order_relaxed); }
    int32_t hostMode() const { return mEditor->host.mode.load(std::memory_order_relaxed); }
    bool hostBypassed() const { return mEditor->host.bypassed.load(std::memory_order_relaxed); }
    uint64_t hostCycles() const { return mEditor->host.cycles.load(std::memory_order_relaxed); }
    uint64_t hostTakeStarts() const { return mEditor->host.takeStarts.load(std::memory_order_relaxed); }
    bool isRecording() const { return mEditor->recording.load(std::memory_order_relaxed); }
    bool isTransportMoving() const { return mEditor->transportMoving.load(std::memory_order_relaxed); }
    bool takeDroppedAudioFlag() { return mEditor->droppedAudio.exchange(false); }
    double sampleRate() const { return mSampleRate; }
    int32_t hopSize() const { return kHopSize; }
    // The host's tempo in BPM (120 when the host doesn't say).
    double hostTempo() const { return mEditor->tempo.load(std::memory_order_relaxed); }
    // The host's time signature (4/4 when the host doesn't say), and where its
    // bars start: see TracerEditorState::barPhaseBeats.
    double hostTimeSignatureTop() const { return mEditor->timeSignatureTop.load(std::memory_order_relaxed); }
    int32_t hostTimeSignatureBottom() const { return mEditor->timeSignatureBottom.load(std::memory_order_relaxed); }
    double hostBarPhaseBeats() const { return mEditor->barPhaseBeats.load(std::memory_order_relaxed); }
    double hostLoopStartBeats() const { return mEditor->loopStartBeats.load(std::memory_order_relaxed); }
    double hostLoopEndBeats() const { return mEditor->loopEndBeats.load(std::memory_order_relaxed); }
    void setNextNoteId(uint32_t id) { mNoteTracer.setNextId(id); }

    // Call on a main-thread timer: allocates recording space ahead of the
    // playhead while in Record mode, and frees cleared audio.
    void maintainStorage(double now) {
        if (mMode == ModeRecord) {
            int64_t playhead = (int64_t)(playheadSeconds() * mSampleRate);
            mEditor->audio.ensureAllocated(playhead - (int64_t)mSampleRate, playhead + (int64_t)(20.0 * mSampleRate));
        }
        mEditor->audio.collectRetired(now);
    }

    void clearRecording(double now) { mEditor->audio.clear(now); }
    int64_t maxRecordingSamples() const { return TimelineAudio::maxSamples(); }

    void loadAudio(int64_t start, const float* samples, int64_t count) { mEditor->audio.loadAudio(start, samples, count); }
    void loadCurve(int64_t firstHop, const float* values, int64_t count) { mEditor->audio.loadCurve(firstHop, values, count); }

    // Converts a take saved at `fromRate` to `toRate` (see Resampler.hpp). Main thread.
    void resampleAudio(const float* input, int64_t inputCount, int64_t inputStart, double fromRate, double toRate,
                       float* output, int64_t outputStart, int64_t outputCount) const {
        resample::audio(input, inputCount, inputStart, fromRate, toRate, output, outputStart, outputCount);
    }
    void resampleCurve(const float* input, int64_t inputCount, int64_t inputFirstHop, double fromRate, double toRate,
                       float* output, int64_t outputFirstHop, int64_t outputCount) const {
        resample::curve(input, inputCount, inputFirstHop, fromRate, toRate, kHopSize, output, outputFirstHop,
                        outputCount);
    }
    void copyAudio(int64_t start, float* out, int64_t count) const { mEditor->audio.copyAudio(start, out, count); }
    void copyCurve(int64_t firstHop, float* out, int64_t count) const {
        for (int64_t i = 0; i < count; ++i) {
            out[i] = mEditor->audio.curveAtHop(firstHop + i);
        }
    }

    /**
     MARK: - Internal Process

     Passes audio through unchanged while accumulating it into a ring buffer;
     every kHopSize new samples, analyzes the most recent kWindowSize samples
     and turns the result into MIDI note/bend actions.
     */
    void process(std::span<float const*> inputBuffers, std::span<float*> outputBuffers, AUEventSampleTime bufferStartTime, AUAudioFrameCount frameCount) {
        assert(inputBuffers.size() >= 1 && outputBuffers.size() >= 1);

        const float* input = inputBuffers[0];
        float* output = outputBuffers[0];
        const int64_t timeline = mCycleTimeline + (int64_t)(bufferStartTime - mCycleSampleTime);
        const bool rolling = mTransportMoving && !mBypassed;
        {
            auto& host = mEditor->host;
            float peak = 0.0f;
            for (AUAudioFrameCount i = 0; i < frameCount; ++i) peak = std::max(peak, std::abs(input[i]));
            host.inputPeak.store(std::max(peak, host.inputPeak.load(std::memory_order_relaxed)), std::memory_order_relaxed);
            host.mode.store((int32_t)mMode, std::memory_order_relaxed);
            host.bypassed.store(mBypassed, std::memory_order_relaxed);
        }

        if (mMode == ModeLive) {
            closeRecording();
            stopPlaybackNote(bufferStartTime);
            processLive(input, output, frameCount);
            return;
        }
        mLiveRunning = nullptr;

        if (mMode == ModePlay) {
            closeRecording();
            if (rolling) {
                const EditSnapshot& edits = mEditor->edits.acquire();
                mRenderer.render(mEditor->audio, edits, timeline, (int)frameCount, input, output);
                emitPlaybackMidi(edits, timeline, bufferStartTime, frameCount);
            } else {
                std::copy(input, input + frameCount, output);
                mRenderer.reset();
                stopPlaybackNote(bufferStartTime);
            }
            return;
        }

        stopPlaybackNote(bufferStartTime);
        const bool recording = rolling;
        if (recording) {
            record(input, timeline, frameCount);
        } else {
            closeRecording();
        }

        AUAudioFrameCount processed = 0;
        while (processed < frameCount) {
            int samplesUntilNextHop = kHopSize - mSamplesSinceLastHop;
            AUAudioFrameCount chunk = std::min((AUAudioFrameCount)samplesUntilNextHop, frameCount - processed);

            filterForAnalysis(input + processed, (int)chunk);
            mRingBuffer.write(mFilterScratch.data(), (int)chunk);
            std::copy(input + processed, input + processed + chunk, output + processed);

            mSamplesSinceLastHop += (int)chunk;
            processed += chunk;

            if (mSamplesSinceLastHop >= kHopSize) {
                mSamplesSinceLastHop = 0;
                runAnalysisHop(bufferStartTime + (AUEventSampleTime)processed, timeline + (int64_t)processed, recording);
            }
        }
    }

    void handleOneEvent(AUEventSampleTime now, AURenderEvent const* event) {
        switch (event->head.eventType) {
            case AURenderEventParameter:
                handleParameterEvent(now, event->parameter);
                break;

            // Keys held on the MIDI input set Live mode's target note.
            case AURenderEventMIDI:
                if (event->MIDI.length > 0) {
                    mHeldNotes.handleMidi(event->MIDI.data[0], event->MIDI.length > 1 ? event->MIDI.data[1] : 0,
                                          event->MIDI.length > 2 ? event->MIDI.data[2] : 0);
                }
                break;

            case AURenderEventMIDIEventList:
                handleEventList(event->MIDIEventsList.eventList);
                break;

            default:
                break;
        }
    }

    /*
     Universal MIDI Packets, for hosts that speak MIDI 2.0 to the AU: MIDI 1.0
     channel voice (type 2, one word) and MIDI 2.0 channel voice (type 4, two
     words, where a note on always sounds). Other message types are skipped
     by their size.
     */
    void handleEventList(const MIDIEventList& list) {
        const MIDIEventPacket* packet = &list.packet[0];
        for (UInt32 p = 0; p < list.numPackets; ++p) {
            for (UInt32 w = 0; w < packet->wordCount;) {
                const UInt32 word = packet->words[w];
                const UInt32 type = word >> 28;
                const auto status = (uint8_t)((word >> 16) & 0xFF);
                const auto note = (uint8_t)((word >> 8) & 0x7F);
                if (type == 0x2) {
                    mHeldNotes.handleMidi(status, note, (uint8_t)(word & 0x7F));
                } else if (type == 0x4 && w + 1 < packet->wordCount) {
                    const auto velocity = (uint8_t)std::max<UInt32>(1, packet->words[w + 1] >> 25);
                    mHeldNotes.handleMidi(status, note, velocity);
                }
                static constexpr UInt32 kWordsForType[16] = {1, 1, 1, 2, 2, 4, 1, 1, 2, 2, 2, 3, 3, 4, 4, 4};
                w += kWordsForType[type];
            }
            packet = reinterpret_cast<const MIDIEventPacket*>(&packet->words[packet->wordCount]);
        }
    }

    void handleParameterEvent(AUEventSampleTime now, AUParameterEvent const& parameterEvent) {
        setParameter(parameterEvent.parameterAddress, parameterEvent.value);
    }

    // MARK: - Member Variables
    double mSampleRate = 44100.0;
    bool mBypassed = false;
    AUAudioFrameCount mMaxFramesToRender = 1024;
    AUMIDIOutputEventBlock mMIDIOutputEventBlock = nullptr;
    AUHostTransportStateBlock mTransportStateBlock = nullptr;
    AUHostMusicalContextBlock mMusicalContextBlock = nullptr;

private:
    // MARK: Recording

    void record(const float* input, int64_t timeline, AUAudioFrameCount frameCount) {
        // Switching Keep Notes starts a new pass here, so it takes effect at once.
        const bool startsPass = !mSegmentOpen || mKeepNotes != mSegmentKeepsNotes ||
            !TimelineAudio::continuesTake(timeline, mRecordExpected, mSampleRate);
        if (startsPass) {
            closeRecording();
            mSegmentOpen = true;
            mSegmentKeepsNotes = mKeepNotes;
            sendSegmentEvent(TraceEvent::SegmentStart, timeline);
            mEditor->host.takeStarts.fetch_add(1, std::memory_order_relaxed);
            mEditor->recording.store(true, std::memory_order_relaxed);
        }
        const auto write = [&](int64_t first, int64_t count) {
            if (!mEditor->audio.write(first, input + (first - timeline), count)) {
                mEditor->droppedAudio.store(true, std::memory_order_relaxed);
            }
        };
        if (mSegmentKeepsNotes) {
            mEditor->edits.acquire().forEachUnkept(timeline, (int64_t)frameCount, mSampleRate, write);
        } else {
            write(timeline, (int64_t)frameCount);
        }
        mEditor->passAudio.write(timeline, input, (int64_t)frameCount, startsPass);
        mRecordExpected = timeline + (int64_t)frameCount;
        mEditor->recordHeadSeconds.store((double)mRecordExpected / mSampleRate, std::memory_order_relaxed);
    }

    void closeRecording() {
        if (!mSegmentOpen) {
            return;
        }
        mSegmentOpen = false;
        mNoteTracer.close((double)mRecordExpected / mSampleRate);
        sendSegmentEvent(TraceEvent::SegmentEnd, mRecordExpected);
        mEditor->recording.store(false, std::memory_order_relaxed);
    }

    void sendSegmentEvent(TraceEvent::Kind kind, int64_t timeline) {
        TraceEvent event;
        event.kind = kind;
        event.id = ++mSegmentId;
        event.time = (double)timeline / mSampleRate;
        event.value = mSegmentKeepsNotes ? 1.0 : 0.0;
        mEditor->events.push(event);
    }

    // MARK: Live correction

    void processLive(const float* input, float* output, AUAudioFrameCount frameCount) {
        LiveCorrector* corrector = mLowLatency ? &mLiveLowLatency : &mLive;
        if (corrector != mLiveRunning) {
            corrector->reset();
            mLiveRunning = corrector;
        }
        LiveCorrector::Settings settings = mLiveSettings;
        settings.scaleMask = scale::pitchClassMask(mLiveKey, mLiveScale, mCustomScale);
        settings.gateDb = mGateThresholdDb;
        settings.sensitivity = mSensitivity;
        settings.autoKey = mLiveScale == scale::Auto;
        settings.midiNote = mHeldNotes.current();
        settings.passThrough = mPassThrough;
        corrector->setSettings(settings);

        corrector->process(input, output, (int)frameCount, mBypassed);

        const double pitch = corrector->detectedPitch();
        const bool active = pitch > 0.0 && !mBypassed;
        updateMeters(active, active ? (int)std::lround(corrector->targetNote()) : -1,
                     active ? (float)midiToFrequency(pitch) : 0.0f);
    }

    // MARK: Playback MIDI

    void emitPlaybackMidi(const EditSnapshot& edits, int64_t timeline, AUEventSampleTime bufferStartTime, AUAudioFrameCount frameCount) {
        if (!TimelineAudio::continuesTake(timeline, mPlaybackExpected, mSampleRate)) {
            stopPlaybackNote(bufferStartTime);
        }
        mPlaybackExpected = timeline + (int64_t)frameCount;

        const double from = (double)timeline / mSampleRate;
        const double to = (double)mPlaybackExpected / mSampleRate;
        auto offsetOf = [&](double seconds) {
            return bufferStartTime + (AUEventSampleTime)std::clamp<int64_t>((int64_t)std::llround((seconds - from) * mSampleRate), 0, (int64_t)frameCount - 1);
        };

        for (int i = 0; i < edits.noteCount; ++i) {
            const TracerNoteData& note = edits.notes[(size_t)i];
            if (note.end < from) {
                continue;
            }
            if (note.start >= to) {
                break;
            }
            int midiNote = std::clamp((int)std::lround(note.pitch), 0, 127);
            if (note.start >= from) {
                stopPlaybackNote(offsetOf(note.start));
                sendMidi(offsetOf(note.start), 0x90, (uint8_t)midiNote, (uint8_t)std::clamp((int)note.velocity, 1, 127));
                mPlayingNote = midiNote;
                updateMeters(true, midiNote, (float)midiToFrequency(note.pitch));
            }
            if (note.end < to && mPlayingNote == midiNote) {
                stopPlaybackNote(offsetOf(note.end));
            }
        }
    }

    void stopPlaybackNote(AUEventSampleTime time) {
        if (mPlayingNote < 0) {
            return;
        }
        sendMidi(time, 0x80, (uint8_t)mPlayingNote, 0);
        mPlayingNote = -1;
        updateMeters(false, -1, 0.0f);
    }

    void sendMidi(AUEventSampleTime time, uint8_t status, uint8_t data1, uint8_t data2) {
        if (!mMIDIOutputEventBlock) {
            return;
        }
        uint8_t bytes[3] = {status, (uint8_t)(data1 & 0x7F), (uint8_t)(data2 & 0x7F)};
        mMIDIOutputEventBlock(time, 0, 3, bytes);
    }

    // MARK: Analysis

    void runAnalysisHop(AUEventSampleTime hopTime, int64_t hopTimeline, bool recording) {
        // The middle of the analysis window, on the timeline.
        const int64_t centerSample = hopTimeline - kWindowSize / 2;
        const double centerSeconds = (double)centerSample / mSampleRate;
        const double confirmSeconds = (double)(kConfirmHops * kHopSize) / mSampleRate;

        if (mBypassed) {
            emitActions(hopTime, mNoteStateMachine.update(false, -1, 0.0, 0, false));
            mNoteTracer.close(centerSeconds);
            updateMeters(false, -1, 0.0f);
            return;
        }

        mRingBuffer.copyLatestWindow(mAnalysisWindow.data(), kWindowSize);
        const tracing::HopResult hop = tracing::analyze(mPitchDetector, mAnalysisWindow.data(), kWindowSize,
                                                        mGateThresholdDb, mSensitivity, mLowestNote, mHighestNote);
        mMeterInputDb = hop.levelDb;

        NoteActionList actions = mNoteStateMachine.update(hop.gatesPassed, hop.note, hop.cents, hop.velocity, mPitchBendEnable);
        emitActions(hopTime, actions);

        if (recording && centerSample >= 0 && !(mSegmentKeepsNotes && mEditor->edits.acquire().isKept(centerSeconds))) {
            mEditor->audio.writeCurve(centerSample / kHopSize, (float)hop.pitch);
        }
        mNoteTracer.hop(recording, centerSeconds, confirmSeconds, actions, hop.pitch);
        updateMeters(mNoteStateMachine.isSustaining(), mNoteStateMachine.sustainedNote(), (float)hop.frequencyHz);
    }

    /*
     Runs Low Cut and High Cut (two stages each, 24 dB an octave) over what
     the detector hears into mFilterScratch. Chunks are at most a hop long.
     A cut at the edge of its range is off.
     */
    void filterForAnalysis(const float* input, int count) {
        if (mFiltersDirty) {
            mFiltersDirty = false;
            const Biquad lowCut = Biquad::highPass(std::max(20.0f, mLowCutHz), mSampleRate);
            const Biquad highCut = Biquad::lowPass(std::min(mHighCutHz, (float)(0.45 * mSampleRate)), mSampleRate);
            mInputFilters[0].setCoefficients(lowCut);
            mInputFilters[1].setCoefficients(lowCut);
            mInputFilters[2].setCoefficients(highCut);
            mInputFilters[3].setCoefficients(highCut);
        }
        const bool lowCutOn = mLowCutHz > kLowCutOffHz;
        const bool highCutOn = mHighCutHz < kHighCutOffHz && mHighCutHz < 0.45 * mSampleRate;
        for (int i = 0; i < count; ++i) {
            float sample = input[i];
            if (lowCutOn) sample = mInputFilters[1].process(mInputFilters[0].process(sample));
            if (highCutOn) sample = mInputFilters[3].process(mInputFilters[2].process(sample));
            mFilterScratch[(size_t)i] = sample;
        }
    }

    void updateMeters(bool active, int note, float frequencyHz) {
        mMeterNoteActive = active ? 1.0f : 0.0f;
        mMeterNote = active ? (float)note : 0.0f;
        mMeterFrequency = active ? frequencyHz : 0.0f;
    }

    void emitActions(AUEventSampleTime hopTime, const NoteActionList& actions) {
        if (!mMIDIOutputEventBlock) {
            return;
        }
        for (int i = 0; i < actions.count; ++i) {
            const NoteAction& action = actions.actions[i];
            uint8_t bytes[3];
            switch (action.kind) {
                case NoteAction::Kind::NoteOn:
                    writeNoteOn(0, action.note, action.velocity, bytes);
                    break;
                case NoteAction::Kind::NoteOff:
                    writeNoteOff(0, action.note, bytes);
                    break;
                case NoteAction::Kind::PitchBend:
                    writePitchBend(0, action.bend14, bytes);
                    break;
            }
            mMIDIOutputEventBlock(hopTime, 0, 3, bytes);
        }
    }

    float mGateThresholdDb = -40.0f;
    float mSensitivity = 0.5f;
    // Only the whole-take tracer uses these three; see TracerEditor.traceOptions().
    float mNoteSplit = 0.5f;
    float mMinimumNoteMs = 60.0f;
    float mJoinGapsMs = 0.0f;
    // Input (what the detector hears). Matching the parameter defaults.
    static constexpr float kLowCutOffHz = 20.5f;
    static constexpr float kHighCutOffHz = 15999.0f;
    float mLowCutHz = 60.0f;
    float mHighCutHz = 16000.0f;
    int mLowestNote = 36;
    int mHighestNote = 84;
    bool mFiltersDirty = true;
    std::array<Biquad, 4> mInputFilters{};
    std::array<float, kHopSize> mFilterScratch{};
    float mMeterInputDb = -120.0f;
    bool mPitchBendEnable = true;
    // Capture leaves existing notes alone. The editor reads it and publishes
    // what to keep, so the render thread only looks at the snapshot.
    bool mKeepNotes = true;
    bool mSegmentKeepsNotes = true;  // Keep Notes, as the pass being recorded has it

    AnalysisRingBuffer mRingBuffer;
    std::vector<float> mAnalysisWindow;
    int mSamplesSinceLastHop = 0;
    YinPitchDetector mPitchDetector;
    NoteStateMachine mNoteStateMachine;

    float mMeterNote = 0.0f;
    float mMeterFrequency = 0.0f;
    float mMeterNoteActive = 0.0f;

    Mode mMode = ModeRecord;

    LiveCorrector mLive;
    LiveCorrector mLiveLowLatency;
    LiveCorrector* mLiveRunning = nullptr;
    LiveCorrector::Settings mLiveSettings;
    int mLiveKey = 0;
    int mLiveScale = scale::Chromatic;
    uint16_t mCustomScale = scale::kAllNotes;
    bool mLowLatency = false;
    bool mPassThrough = false;
    HeldNotes mHeldNotes;
    std::shared_ptr<TracerEditorState> mEditor;
    NoteTracer mNoteTracer;
    PsolaRenderer mRenderer;

    AUEventSampleTime mCycleSampleTime = 0;
    int64_t mCycleTimeline = 0;
    int64_t mFreeRunTimeline = 0;
    bool mTransportMoving = false;
    bool mHaveLastBeat = false;
    bool mHaveHostTimeline = false;
    int64_t mLastHostTimeline = 0;
    int64_t mLastCycleEnd = 0;
    double mLastBeat = 0.0;

    bool mSegmentOpen = false;
    int64_t mRecordExpected = 0;
    uint32_t mSegmentId = 0;

    int64_t mPlaybackExpected = 0;
    int mPlayingNote = -1;
};
