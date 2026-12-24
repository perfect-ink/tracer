#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

#include "EditModel.hpp"
#include "MidiMath.hpp"
#include "PitchTrack.hpp"
#include "TimelineAudio.hpp"

// Import Audio's settings. The filters only clean up what the detector
// hears; the imported audio itself plays back untouched.
struct TraceOptions {
    float gateThresholdDb = -40.0f;
    float sensitivity = 0.5f;
    double lowCutHz = 0.0;       // high-pass; 0 = off
    double highCutHz = 0.0;      // low-pass; 0 = off
    double legatoSeconds = 0.0;  // join notes separated by gaps up to this long; 0 = off
    int lowestNote = 0;          // pitches outside this MIDI range count as unvoiced
    int highestNote = 127;
    double minimumNoteSeconds = 0.0;  // shorter notes are dropped
};

/*
 OfflineTracer

 Traces a vocal that already exists: an imported audio file, or a take
 once Record mode stops. Seeing the whole take lets it track pitch more
 carefully than the live hop-by-hop tracer (PitchTrack.hpp). The result is
 the events Record mode sends (a segment around the take and its notes) and
 the pitch curve, ready for TracerEditor to load.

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
    void trace(const float* input, int64_t count, double sampleRate, int64_t startSample,
               const TraceOptions& options) {
        constexpr int hop = TimelineAudio::kHopSize;
        mEvents.clear();
        mCurve.clear();
        mFirstHop = startSample / hop;

        std::vector<float> filtered(input, input + count);
        // Two stages each, for a steep 24 dB/octave cut.
        for (int stage = 0; stage < 2; ++stage) {
            if (options.lowCutHz > 20.0) {
                Biquad::highPass(options.lowCutHz, sampleRate).run(filtered);
            }
            if (options.highCutHz > 0.0 && options.highCutHz < 0.45 * sampleRate) {
                Biquad::lowPass(options.highCutHz, sampleRate).run(filtered);
            }
        }
        pitchtrack::Options trackOptions;
        trackOptions.gateThresholdDb = options.gateThresholdDb;
        trackOptions.sensitivity = options.sensitivity;
        trackOptions.lowestNote = options.lowestNote;
        trackOptions.highestNote = options.highestNote;
        pitchtrack::Tracker tracker;
        tracker.analyze(filtered.data(), count, sampleRate, hop, trackOptions);
        mCurve = tracker.pitch();

        const double startSeconds = (double)startSample / sampleRate;
        const double endSeconds = (double)(startSample + count) / sampleRate;
        const double hopSeconds = (double)hop / sampleRate;
        addSegment(TraceEvent::SegmentStart, startSeconds);
        uint32_t id = kFirstNoteId;
        for (const pitchtrack::Note& note : tracker.notes()) {
            TraceEvent start;
            start.kind = TraceEvent::NoteStart;
            start.id = id;
            start.time = startSeconds + (double)note.firstSlot * hopSeconds;
            start.value = std::round(note.pitch);
            start.velocity = decibelsToVelocity(note.levelDb, options.gateThresholdDb) / 127.0f;
            mEvents.push_back(start);
            TraceEvent end = start;
            end.kind = TraceEvent::NoteEnd;
            end.time = std::min(endSeconds, startSeconds + (double)(note.lastSlot + 1) * hopSeconds);
            end.value = note.pitch;
            mEvents.push_back(end);
            ++id;
        }
        addSegment(TraceEvent::SegmentEnd, endSeconds);
        if (options.minimumNoteSeconds > 0.0) {
            dropShortNotes(options.minimumNoteSeconds);
        }
        if (options.legatoSeconds > 0.0) {
            joinGaps(options.legatoSeconds);
        }
    }

    int32_t eventCount() const { return (int32_t)mEvents.size(); }
    TraceEvent eventAt(int32_t index) const { return mEvents[(size_t)index]; }
    int64_t firstHop() const { return mFirstHop; }
    int64_t curveCount() const { return (int64_t)mCurve.size(); }
    // Read one value at a time: Swift hides methods that return pointers
    // into the object.
    float curveAt(int64_t index) const { return mCurve[(size_t)index]; }

private:
    // RBJ cookbook second-order filter, run once over the whole take.
    struct Biquad {
        double b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0;

        static Biquad make(double hz, double sampleRate, bool highPass) {
            const double w = 2.0 * M_PI * hz / sampleRate;
            const double alpha = std::sin(w) / (2.0 * M_SQRT1_2);
            const double cosW = std::cos(w);
            const double a0 = 1.0 + alpha;
            Biquad f;
            const double edge = highPass ? (1.0 + cosW) / 2.0 : (1.0 - cosW) / 2.0;
            f.b0 = edge / a0;
            f.b1 = (highPass ? -2.0 * edge : 2.0 * edge) / a0;
            f.b2 = edge / a0;
            f.a1 = -2.0 * cosW / a0;
            f.a2 = (1.0 - alpha) / a0;
            return f;
        }
        static Biquad highPass(double hz, double sampleRate) { return make(hz, sampleRate, true); }
        static Biquad lowPass(double hz, double sampleRate) { return make(hz, sampleRate, false); }

        void run(std::vector<float>& samples) const {
            double x1 = 0, x2 = 0, y1 = 0, y2 = 0;
            for (float& sample : samples) {
                const double x = sample;
                const double y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2;
                x2 = x1;
                x1 = x;
                y2 = y1;
                y1 = y;
                sample = (float)y;
            }
        }
    };

    void dropShortNotes(double minimum) {
        std::vector<TraceEvent> kept;
        kept.reserve(mEvents.size());
        for (size_t i = 0; i < mEvents.size(); ++i) {
            const TraceEvent& event = mEvents[i];
            if (event.kind == TraceEvent::NoteStart) {
                auto end = std::find_if(mEvents.begin() + (long)i + 1, mEvents.end(), [&](const TraceEvent& e) {
                    return e.kind == TraceEvent::NoteEnd && e.id == event.id;
                });
                if (end != mEvents.end() && end->time - event.time < minimum) {
                    continue;
                }
            } else if (event.kind == TraceEvent::NoteEnd) {
                const bool started = std::any_of(kept.begin(), kept.end(), [&](const TraceEvent& e) {
                    return e.kind == TraceEvent::NoteStart && e.id == event.id;
                });
                if (!started) {
                    continue;
                }
            }
            kept.push_back(event);
        }
        mEvents = std::move(kept);
    }

    // Legato: a note that ends shortly before the next one starts runs on
    // until it does, so the notes join.
    void joinGaps(double maxGap) {
        for (size_t i = 0; i + 1 < mEvents.size(); ++i) {
            TraceEvent& end = mEvents[i];
            if (end.kind != TraceEvent::NoteEnd) {
                continue;
            }
            for (size_t j = i + 1; j < mEvents.size(); ++j) {
                const TraceEvent& next = mEvents[j];
                if (next.kind == TraceEvent::NoteStart) {
                    if (next.time - end.time <= maxGap) {
                        end.time = std::max(end.time, next.time);
                    }
                    break;
                }
            }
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
