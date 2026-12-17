#pragma once

#include <algorithm>
#include <cstdint>

#include "EditModel.hpp"
#include "NoteStateMachine.hpp"

/*
 NoteTracer

 Turns the note on/off decisions NoteStateMachine already makes for MIDI
 output into traced notes on the host timeline while Tracer is recording:
 a start, an end and the note's average sung pitch. Notes go to the main
 thread as TraceEvents. Render-thread safe: no allocation, no locks.
 */
class NoteTracer {
public:
    using EventQueue = SpscQueue<TraceEvent, 1024>;

    void setQueue(EventQueue* queue) { mQueue = queue; }
    void setNextId(uint32_t id) { mNextId = id; }

    /*
     One analysis hop. `centerSeconds` is the timeline time at the middle of
     the analysis window; `pitch` is the detected fractional MIDI note (0 when
     the gates failed). `confirmSeconds` is how long the state machine waits
     before it confirms a note, so the start is moved back by that much.
     */
    void hop(bool recording, double centerSeconds, double confirmSeconds,
             const NoteActionList& actions, double pitch) {
        if (!recording) {
            close(mLastTime);
            return;
        }
        mLastTime = centerSeconds;

        for (int i = 0; i < actions.count; ++i) {
            const NoteAction& action = actions.actions[i];
            if (action.kind == NoteAction::Kind::NoteOff) {
                close(centerSeconds);
            } else if (action.kind == NoteAction::Kind::NoteOn) {
                close(centerSeconds - confirmSeconds);
                open(centerSeconds - confirmSeconds, action.note, action.velocity);
            }
        }

        if (mOpen && pitch > 0.0) {
            mPitchSum += pitch;
            ++mPitchCount;
        }
    }

    // Ends any open note (for example when recording stops or jumps).
    void close(double seconds) {
        if (!mOpen) {
            return;
        }
        mOpen = false;
        TraceEvent event;
        event.kind = TraceEvent::NoteEnd;
        event.id = mOpenId;
        event.time = std::max(seconds, mOpenStart);
        event.value = mPitchCount > 0 ? mPitchSum / (double)mPitchCount : mOpenNote;
        send(event);
    }

    bool isOpen() const { return mOpen; }

private:
    void open(double seconds, uint8_t note, uint8_t velocity) {
        mOpen = true;
        mOpenId = mNextId++;
        mOpenStart = seconds;
        mOpenNote = note;
        mPitchSum = 0.0;
        mPitchCount = 0;
        TraceEvent event;
        event.kind = TraceEvent::NoteStart;
        event.id = mOpenId;
        event.time = seconds;
        event.value = note;
        event.velocity = velocity / 127.0f;
        send(event);
    }

    void send(const TraceEvent& event) {
        if (mQueue) {
            mQueue->push(event);
        }
    }

    EventQueue* mQueue = nullptr;
    uint32_t mNextId = 1;
    bool mOpen = false;
    uint32_t mOpenId = 0;
    double mOpenStart = 0.0;
    double mOpenNote = 0.0;
    double mPitchSum = 0.0;
    int mPitchCount = 0;
    double mLastTime = 0.0;
};
