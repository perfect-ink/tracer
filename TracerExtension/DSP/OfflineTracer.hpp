#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

#include "Biquad.hpp"
#include "EditModel.hpp"
#include "MidiMath.hpp"
#include "OctaveCheck.hpp"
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
    double noteSplit = 0.5;      // see pitchtrack::Options
    double joinGapSeconds = 0.0;
    double nearbyPitch = 0.0;
    bool checksOctaves = true;   // mark notes that might be an octave off (OctaveCheck.hpp)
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
        trackOptions.noteSplit = options.noteSplit;
        trackOptions.joinGapSeconds = options.joinGapSeconds;
        trackOptions.nearbyPitch = options.nearbyPitch;
        pitchtrack::Tracker tracker;
        tracker.analyze(filtered.data(), count, sampleRate, hop, trackOptions);
        mCurve = tracker.pitch();

        const double startSeconds = (double)startSample / sampleRate;
        const double endSeconds = (double)(startSample + count) / sampleRate;
        const double hopSeconds = (double)hop / sampleRate;
        addSegment(TraceEvent::SegmentStart, startSeconds);
        uint32_t id = kFirstNoteId;
        const std::vector<pitchtrack::Note> notes = tracker.notes();
        std::vector<int> others(notes.size(), 0);
        if (options.checksOctaves) {
            others = octavecheck::otherOctaves(filtered.data(), count, sampleRate, hop, notes);
        }
        for (size_t i = 0; i < notes.size(); ++i) {
            const pitchtrack::Note& note = notes[i];
            TraceEvent start;
            start.kind = TraceEvent::NoteStart;
            start.id = id;
            start.time = startSeconds + (double)note.firstSlot * hopSeconds;
            start.value = std::round(note.pitch);
            start.velocity = decibelsToVelocity(note.levelDb, options.gateThresholdDb) / 127.0f;
            start.otherOctave = (float)others[i];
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
