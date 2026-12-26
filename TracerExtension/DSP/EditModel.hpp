#pragma once

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>

/*
 The edit model the render thread plays back: the notes as the person has
 edited them, and the timeline ranges Tracer has recorded audio for.

 Times are in seconds so the model doesn't depend on the sample rate. A note
 keeps where it was sung (source) separately from where it plays now
 (destination); when the two lengths differ, the note is time-stretched.
 */
struct TracerNoteData {
    double sourceStart = 0.0;
    double sourceEnd = 0.0;
    double start = 0.0;
    double end = 0.0;
    // Target pitch, a fractional MIDI note number.
    double pitch = 60.0;
    // Average sung pitch over the note, as traced.
    double center = 60.0;
    // Added to the traced pitch curve inside the note, in semitones: 12 or
    // -12 where the trace heard the wrong octave. `center` includes it.
    float octaveOffset = 0.0f;
    // 0...1: how far the note's average tuning is pulled onto `pitch`.
    float centerAmount = 0.0f;
    // 0...1: how far the slow wander around the average is flattened.
    float driftAmount = 0.0f;
    // 0...2: how much of the sung vibrato (the pitch movement faster than
    // about 3 Hz) is kept; 1 leaves it as sung.
    float vibratoAmount = 1.0f;
    // How long the pitch takes to glide into this note, in seconds.
    float transitionSeconds = 0.045f;
    float gainDb = 0.0f;
    float formantSemitones = 0.0f;
    // MIDI velocity (1...127) used when the note plays as MIDI.
    float velocity = 100.0f;
    // A pitch curve drawn by hand: drawnCount values in EditSnapshot::drawn
    // from drawnOffset, spread evenly over the note, in semitones from
    // `pitch` (so it moves with the note); kUndrawn where nothing was drawn.
    int32_t drawnOffset = 0;
    int32_t drawnCount = 0;
};

constexpr float kUndrawn = -1000.0f;

struct TracerRegionData {
    double start = 0.0;
    double end = 0.0;
};

struct EditSnapshot {
    static constexpr int kMaxNotes = 4096;
    static constexpr int kMaxRegions = 256;
    // Room for drawn curves: about 23 minutes at one value per 256 samples.
    static constexpr int kMaxDrawn = 1 << 18;
    static constexpr int kMaxKept = 8192;

    // Sorted by destination start, non-overlapping (the publisher sorts them).
    std::array<TracerNoteData, kMaxNotes> notes;
    int noteCount = 0;
    std::array<TracerRegionData, kMaxRegions> regions;
    int regionCount = 0;
    std::array<float, kMaxDrawn> drawn;
    // Stretches of the recording that Capture leaves alone, because a note
    // there is being kept. Sorted and non-overlapping.
    std::array<TracerRegionData, kMaxKept> kept;
    int keptCount = 0;
    uint64_t version = 0;

    // Index of the first kept stretch that ends after `seconds`.
    int keptFrom(double seconds) const {
        int lo = 0, hi = keptCount;
        while (lo < hi) {
            const int mid = (lo + hi) / 2;
            if (kept[(size_t)mid].end <= seconds) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    bool isKept(double seconds) const {
        const int i = keptFrom(seconds);
        return i < keptCount && kept[(size_t)i].start <= seconds;
    }

    // Calls `write(first, count)` for each run of samples in
    // [start, start + count) that isn't kept.
    template <typename Write>
    void forEachUnkept(int64_t start, int64_t count, double sampleRate, Write&& write) const {
        const int64_t end = start + count;
        int64_t at = start;
        for (int i = keptFrom((double)start / sampleRate); i < keptCount && at < end; ++i) {
            const auto keptStart = (int64_t)std::floor(kept[(size_t)i].start * sampleRate);
            const auto keptEnd = (int64_t)std::ceil(kept[(size_t)i].end * sampleRate);
            if (keptStart >= end) {
                break;
            }
            if (keptStart > at) {
                write(at, keptStart - at);
            }
            at = std::max(at, keptEnd);
        }
        if (at < end) {
            write(at, end - at);
        }
    }

    /*
     The drawn pitch (semitones from the note's pitch) at `fraction` (0...1)
     of the way through `note`, or kUndrawn. Between two drawn values it
     interpolates; next to an undrawn one it takes the nearer value.
     */
    float drawnAt(const TracerNoteData& note, double fraction) const {
        if (note.drawnCount <= 0) {
            return kUndrawn;
        }
        const double position = std::clamp(fraction, 0.0, 1.0) * (double)(note.drawnCount - 1);
        const auto lower = (int32_t)std::floor(position);
        const int32_t upper = std::min(lower + 1, note.drawnCount - 1);
        const float a = drawn[(size_t)(note.drawnOffset + lower)];
        const float b = drawn[(size_t)(note.drawnOffset + upper)];
        const double t = position - (double)lower;
        if (a != kUndrawn && b != kUndrawn) {
            return (float)(a + (b - a) * t);
        }
        return t < 0.5 ? a : b;
    }

    bool regionContains(double seconds) const {
        for (int i = 0; i < regionCount; ++i) {
            if (seconds >= regions[i].start && seconds < regions[i].end) {
                return true;
            }
        }
        return false;
    }

    // Index of the note whose destination covers `seconds`, or -1.
    int noteAt(double seconds) const {
        int lo = 0, hi = noteCount;
        while (lo < hi) {
            int mid = (lo + hi) / 2;
            if (notes[mid].end <= seconds) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo < noteCount && notes[lo].start <= seconds) {
            return lo;
        }
        return -1;
    }

    /*
     Where the audio heard at destination time `seconds` was sung.

     Inside a note the destination maps linearly onto its source range, which
     time-stretches a resized note. The gaps between notes stretch to join one
     note's sung end to the next note's sung start, so breaths and consonants
     follow the notes around them. Before the first and after the last note,
     time runs one to one.
     */
    double sourceTime(double seconds) const {
        if (noteCount == 0) {
            return seconds;
        }
        int lo = 0, hi = noteCount;
        while (lo < hi) {
            int mid = (lo + hi) / 2;
            if (notes[mid].start <= seconds) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        int before = lo - 1;  // last note starting at or before `seconds`
        if (before < 0) {
            const TracerNoteData& first = notes[0];
            return first.sourceStart + (seconds - first.start);
        }
        const TracerNoteData& note = notes[before];
        if (seconds < note.end) {
            double length = note.end - note.start;
            double t = length > 0.0 ? (seconds - note.start) / length : 0.0;
            return note.sourceStart + t * (note.sourceEnd - note.sourceStart);
        }
        if (before + 1 >= noteCount) {
            return note.sourceEnd + (seconds - note.end);
        }
        const TracerNoteData& next = notes[before + 1];
        double gap = next.start - note.end;
        double sourceGap = next.sourceStart - note.sourceEnd;
        if (gap <= 0.0 || sourceGap < 0.0) {
            // Notes were moved past each other: carry on from where the
            // previous note's audio ended.
            return note.sourceEnd + (seconds - note.end);
        }
        return note.sourceEnd + (seconds - note.end) * (sourceGap / gap);
    }
};

/*
 Hands EditSnapshots from one writer thread (main) to one reader thread
 (render) without locks or allocation: a classic triple buffer. The writer
 fills the back slot and swaps it into the middle; the reader swaps the
 middle into its front slot when a new one is waiting.
 */
class SnapshotExchange {
public:
    SnapshotExchange() {
        for (auto& slot : mSlots) {
            slot = new EditSnapshot();
        }
    }
    ~SnapshotExchange() {
        for (auto* slot : mSlots) {
            delete slot;
        }
    }
    SnapshotExchange(const SnapshotExchange&) = delete;
    SnapshotExchange& operator=(const SnapshotExchange&) = delete;

    // Writer: fill this, then publish().
    EditSnapshot& back() { return *mSlots[mBack]; }

    void publish() {
        mSlots[mBack]->version = ++mVersion;
        int middle = mMiddle.exchange(mBack | kFresh, std::memory_order_acq_rel);
        mBack = middle & kIndexMask;
    }

    // Reader: the newest published snapshot.
    const EditSnapshot& acquire() {
        if (mMiddle.load(std::memory_order_acquire) & kFresh) {
            int middle = mMiddle.exchange(mFront, std::memory_order_acq_rel);
            mFront = middle & kIndexMask;
        }
        return *mSlots[mFront];
    }

private:
    static constexpr int kFresh = 4;
    static constexpr int kIndexMask = 3;

    std::array<EditSnapshot*, 3> mSlots{};
    int mBack = 0;
    std::atomic<int> mMiddle{1};
    int mFront = 2;
    uint64_t mVersion = 0;
};

/*
 What the render thread tells the main thread while recording. Sent through
 a fixed-size single-producer, single-consumer queue.
 */
struct TraceEvent {
    enum Kind : int32_t { NoteStart = 0, NoteEnd = 1, SegmentStart = 2, SegmentEnd = 3 };
    int32_t kind = NoteStart;
    uint32_t id = 0;
    double time = 0.0;     // timeline seconds
    double value = 0.0;    // NoteStart: detected MIDI note; NoteEnd: average pitch; segments: 1 when notes are kept
    float velocity = 0.0f;
    // NoteStart, from OfflineTracer: the octave this note might be in instead,
    // 12 or -12 semitones away, or 0 when it's clear.
    float otherOctave = 0.0f;
};

template <typename T, int Capacity>
class SpscQueue {
    static_assert((Capacity & (Capacity - 1)) == 0, "Capacity must be a power of two");

public:
    bool push(const T& value) {
        uint32_t head = mHead.load(std::memory_order_relaxed);
        uint32_t tail = mTail.load(std::memory_order_acquire);
        if (head - tail >= (uint32_t)Capacity) {
            return false;
        }
        mItems[head & (Capacity - 1)] = value;
        mHead.store(head + 1, std::memory_order_release);
        return true;
    }

    bool pop(T& out) {
        uint32_t tail = mTail.load(std::memory_order_relaxed);
        uint32_t head = mHead.load(std::memory_order_acquire);
        if (tail == head) {
            return false;
        }
        out = mItems[tail & (Capacity - 1)];
        mTail.store(tail + 1, std::memory_order_release);
        return true;
    }

private:
    std::array<T, Capacity> mItems{};
    std::atomic<uint32_t> mHead{0};
    std::atomic<uint32_t> mTail{0};
};
