#pragma once

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <memory>
#include <vector>

/*
 TimelineAudio

 The vocal Tracer has recorded, addressed by host timeline sample, plus the
 pitch curve traced from it (one value per analysis hop, as a fractional MIDI
 note, 0 where unvoiced).

 Storage is a table of fixed-size chunks so memory grows with what was
 actually recorded, not with the length of the song. The render thread never
 allocates: the main thread allocates chunks ahead of the record head
 (ensureAllocated) and the render thread only writes into chunks that exist.
 Chunk pointers are atomics, so both threads can see the table at once.

 Freed chunks are not deleted straight away, because the render thread may
 still be reading one; clear() retires them and collectRetired() deletes them
 once they have been out of the table for a while.
 */
class TimelineAudio {
public:
    static constexpr int kHopSize = 256;
    static constexpr float kLargestSlide = 2.0f;  // semitones between hops; further is a jump to another note
    static constexpr int64_t kChunkSamples = 1 << 16;
    static constexpr int kCurvePerChunk = (int)(kChunkSamples / kHopSize);
    static constexpr int kMaxChunks = 4096;  // ~93 minutes at 48 kHz

    struct Chunk {
        float audio[kChunkSamples];
        float curve[kCurvePerChunk];
    };

    TimelineAudio() {
        for (auto& slot : mChunks) {
            slot.store(nullptr, std::memory_order_relaxed);
        }
    }

    ~TimelineAudio() {
        for (auto& slot : mChunks) {
            delete slot.exchange(nullptr);
        }
        for (auto& retired : mRetired) {
            delete retired.chunk;
        }
    }

    TimelineAudio(const TimelineAudio&) = delete;
    TimelineAudio& operator=(const TimelineAudio&) = delete;

    static int64_t chunkIndex(int64_t sample) { return sample >= 0 ? sample / kChunkSamples : -1; }
    static int64_t maxSamples() { return kChunkSamples * kMaxChunks; }

    /*
     Whether a buffer the host placed at `timeline` carries on the take that
     was expected to continue at `expected`. Hosts round their position, so
     it can be a few samples off from one buffer to the next; only a jump
     of more than 10 ms (a seek, a loop) starts a new take.
     */
    static bool continuesTake(int64_t timeline, int64_t expected, double sampleRate) {
        const int64_t tolerance = std::max<int64_t>(64, (int64_t)(sampleRate * 0.010));
        const int64_t jump = timeline - expected;
        return jump >= -tolerance && jump <= tolerance;
    }

    // MARK: Main thread

    // Allocates (zeroed) every chunk that overlaps [from, to).
    void ensureAllocated(int64_t from, int64_t to) {
        int64_t first = std::max<int64_t>(0, chunkIndex(std::max<int64_t>(0, from)));
        int64_t last = std::min<int64_t>(kMaxChunks - 1, chunkIndex(std::max<int64_t>(0, to - 1)));
        for (int64_t i = first; i <= last; ++i) {
            if (mChunks[(size_t)i].load(std::memory_order_acquire) == nullptr) {
                auto* chunk = new Chunk();
                std::memset(chunk, 0, sizeof(Chunk));
                mChunks[(size_t)i].store(chunk, std::memory_order_release);
            }
        }
    }

    // Removes every chunk. `now` is any monotonic clock in seconds.
    void clear(double now) {
        for (auto& slot : mChunks) {
            if (Chunk* chunk = slot.exchange(nullptr, std::memory_order_acq_rel)) {
                mRetired.push_back({chunk, now});
            }
        }
    }

    // Deletes chunks retired more than `graceSeconds` ago.
    void collectRetired(double now, double graceSeconds = 2.0) {
        auto it = mRetired.begin();
        while (it != mRetired.end()) {
            if (now - it->time >= graceSeconds) {
                delete it->chunk;
                it = mRetired.erase(it);
            } else {
                ++it;
            }
        }
    }

    // Copies audio in, allocating as needed (used when loading saved state).
    void loadAudio(int64_t start, const float* samples, int64_t count) {
        ensureAllocated(start, start + count);
        write(start, samples, count);
    }

    void loadCurve(int64_t firstHop, const float* values, int64_t count) {
        ensureAllocated(firstHop * kHopSize, (firstHop + count) * kHopSize);
        for (int64_t i = 0; i < count; ++i) {
            writeCurve(firstHop + i, values[i]);
        }
    }

    // MARK: Any thread (render-safe)

    // Writes as much as fits into allocated chunks; returns false if any
    // sample landed in a missing chunk and was dropped.
    bool write(int64_t start, const float* samples, int64_t count) {
        bool complete = true;
        int64_t done = 0;
        while (done < count) {
            int64_t sample = start + done;
            int64_t chunk = chunkIndex(sample);
            int64_t offset = sample - chunk * kChunkSamples;
            int64_t span = std::min(count - done, kChunkSamples - offset);
            Chunk* target = chunkAt(chunk);
            if (target) {
                std::memcpy(target->audio + offset, samples + done, (size_t)span * sizeof(float));
            } else {
                complete = false;
            }
            done += span;
        }
        return complete;
    }

    void writeCurve(int64_t hop, float value) {
        if (hop < 0) {
            return;
        }
        int64_t sample = hop * kHopSize;
        if (Chunk* chunk = chunkAt(chunkIndex(sample))) {
            chunk->curve[(sample % kChunkSamples) / kHopSize] = value;
        }
    }

    float sampleAt(int64_t sample) const {
        const Chunk* chunk = chunkAt(chunkIndex(sample));
        return chunk ? chunk->audio[sample % kChunkSamples] : 0.0f;
    }

    // 4-point Hermite interpolation at a fractional sample position.
    float readInterpolated(double position) const {
        double floored = std::floor(position);
        int64_t i = (int64_t)floored;
        float frac = (float)(position - floored);
        float y0 = sampleAt(i - 1), y1 = sampleAt(i), y2 = sampleAt(i + 1), y3 = sampleAt(i + 2);
        float c1 = 0.5f * (y2 - y0);
        float c2 = y0 - 2.5f * y1 + 2.0f * y2 - 0.5f * y3;
        float c3 = 0.5f * (y3 - y0) + 1.5f * (y1 - y2);
        return ((c3 * frac + c2) * frac + c1) * frac + y1;
    }

    // Traced pitch (fractional MIDI note) at a sample, 0 where unvoiced or unrecorded.
    float curveAt(int64_t sample) const {
        if (sample < 0) {
            return 0.0f;
        }
        const Chunk* chunk = chunkAt(chunkIndex(sample));
        return chunk ? chunk->curve[(sample % kChunkSamples) / kHopSize] : 0.0f;
    }

    float curveAtHop(int64_t hop) const { return curveAt(hop * kHopSize); }

    // The traced pitch between hops, so a slide is read as a slide and not as
    // steps that lag behind it. Steps to the hop's own value beside unvoiced
    // hops and where the pitch jumps to another note.
    float pitchAt(double sample) const {
        const auto hop = (int64_t)std::floor(sample / (double)kHopSize);
        const float here = curveAtHop(hop), next = curveAtHop(hop + 1);
        if (here <= 0.0f || next <= 0.0f || std::fabs(next - here) > kLargestSlide) {
            return here;
        }
        return here + (next - here) * (float)(sample / (double)kHopSize - (double)hop);
    }

    void copyAudio(int64_t start, float* out, int64_t count) const {
        for (int64_t i = 0; i < count; ++i) {
            out[i] = sampleAt(start + i);
        }
    }

    bool isAllocated(int64_t sample) const { return chunkAt(chunkIndex(sample)) != nullptr; }

private:
    Chunk* chunkAt(int64_t index) const {
        if (index < 0 || index >= kMaxChunks) {
            return nullptr;
        }
        return mChunks[(size_t)index].load(std::memory_order_acquire);
    }

    struct Retired {
        Chunk* chunk;
        double time;
    };

    std::array<std::atomic<Chunk*>, kMaxChunks> mChunks;
    std::vector<Retired> mRetired;  // main thread only
};
