#pragma once

#include <algorithm>
#include <cstdint>
#include <vector>

#include "EditModel.hpp"
#include "HopAnalysis.hpp"
#include "NoteStateMachine.hpp"
#include "NoteTracer.hpp"
#include "TimelineAudio.hpp"
#include "YinPitchDetector.hpp"

/*
 OfflineTracer

 Traces a vocal that already exists (an imported audio file) the same way
 Record mode traces a live one: the same hop analysis, note state machine
 and NoteTracer, run over the whole file at once instead of in real time.
 The result is the events Record mode would have sent (a segment around the
 file and its notes) and the pitch curve, ready for TracerEditor to load.

 Main thread or a background thread; allocates, so never the render thread.
 */
class OfflineTracer {
public:
    // Ids start high so they can't meet the live tracer's.
    static constexpr uint32_t kFirstNoteId = 0x80000000u;

    /*
     Traces `count` mono samples at `sampleRate`, as if they had been recorded
     at timeline sample `startSample` (a multiple of the hop size).
     */
    void trace(const float* samples, int64_t count, double sampleRate, int64_t startSample,
               float gateThresholdDb, float sensitivity) {
        constexpr int window = tracing::kWindowSize;
        constexpr int hop = TimelineAudio::kHopSize;
        mEvents.clear();
        mCurve.clear();
        mFirstHop = startSample / hop;

        YinPitchDetector detector;
        detector.prepare(sampleRate, window);
        NoteStateMachine stateMachine;
        NoteTracer tracer;
        NoteTracer::EventQueue queue;
        tracer.setQueue(&queue);
        tracer.setNextId(kFirstNoteId);

        const double startSeconds = (double)startSample / sampleRate;
        const double endSeconds = (double)(startSample + count) / sampleRate;
        const double confirmSeconds = (double)(tracing::kConfirmHops * hop) / sampleRate;
        addSegment(TraceEvent::SegmentStart, startSeconds);

        std::vector<float> buffer((size_t)window, 0.0f);
        mCurve.assign((size_t)std::max<int64_t>(0, (count + hop - 1) / hop), 0.0f);
        for (int64_t hopEnd = hop; hopEnd <= count; hopEnd += hop) {
            for (int i = 0; i < window; ++i) {
                const int64_t index = hopEnd - window + i;
                buffer[(size_t)i] = index >= 0 ? samples[index] : 0.0f;
            }
            const tracing::HopResult result = tracing::analyze(detector, buffer.data(), window,
                                                               gateThresholdDb, sensitivity);
            const NoteActionList actions = stateMachine.update(result.gatesPassed, result.note, result.cents,
                                                               result.velocity, false);
            const int64_t center = startSample + hopEnd - window / 2;
            if (center >= startSample) {
                const int64_t slot = center / hop - mFirstHop;
                if (slot >= 0 && slot < (int64_t)mCurve.size()) {
                    mCurve[(size_t)slot] = (float)result.pitch;
                }
            }
            tracer.hop(true, (double)center / sampleRate, confirmSeconds, actions, result.pitch);
            drain(queue);
        }
        tracer.close(endSeconds);
        drain(queue);
        addSegment(TraceEvent::SegmentEnd, endSeconds);
    }

    int32_t eventCount() const { return (int32_t)mEvents.size(); }
    TraceEvent eventAt(int32_t index) const { return mEvents[(size_t)index]; }
    int64_t firstHop() const { return mFirstHop; }
    int64_t curveCount() const { return (int64_t)mCurve.size(); }
    // Read one value at a time: Swift hides methods that return pointers
    // into the object.
    float curveAt(int64_t index) const { return mCurve[(size_t)index]; }

private:
    void drain(NoteTracer::EventQueue& queue) {
        TraceEvent event;
        while (queue.pop(event)) {
            mEvents.push_back(event);
        }
    }

    void addSegment(TraceEvent::Kind kind, double seconds) {
        TraceEvent event;
        event.kind = kind;
        event.id = 0;
        event.time = seconds;
        mEvents.push_back(event);
    }

    std::vector<TraceEvent> mEvents;
    std::vector<float> mCurve;
    int64_t mFirstHop = 0;
};
