#pragma once

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <vector>

#include "EditModel.hpp"

struct PassAudioBlock {
    int64_t start = 0;  // timeline sample
    int64_t count = 0;
    bool startsPass = false;
};

/*
 PassAudio

 What each capture pass sings, handed from the render thread to the main
 thread. The recording itself leaves out stretches whose notes are kept, so
 without this a second pass over them would go unheard. The main thread
 compares it with the notes already there.

 One writer (render) and one reader (main), no locks. When the reader falls
 behind, the block is dropped, which it sees as a gap in the timeline.
 */
class PassAudio {
public:
    // About 2.7 s at 48 kHz; the main thread reads it 30 times a second.
    static constexpr int64_t kCapacity = 1 << 17;

    PassAudio() : mSamples((size_t)kCapacity) {}

    // Render thread. A pass can start right where the last one ended, so the
    // first block of each says so.
    void write(int64_t timeline, const float* input, int64_t count, bool startsPass) {
        if (count <= 0 || mHead + count - mTail.load(std::memory_order_acquire) > kCapacity) {
            return;
        }
        const int64_t at = mHead & (kCapacity - 1);
        const int64_t first = std::min(count, kCapacity - at);
        std::copy(input, input + first, mSamples.begin() + at);
        std::copy(input + first, input + count, mSamples.begin());
        // Pushing the block is what shows its samples to the reader.
        if (mBlocks.push(PassAudioBlock{timeline, count, startsPass})) {
            mHead += count;
        }
    }

    // Main thread: the next block, whose samples `read` then takes.
    bool next(PassAudioBlock& block) { return mBlocks.pop(block); }

    // Main thread: copies the samples of the block `next` just gave.
    void read(float* out, int64_t count) {
        const int64_t tail = mTail.load(std::memory_order_relaxed);
        const int64_t at = tail & (kCapacity - 1);
        const int64_t first = std::min(count, kCapacity - at);
        std::copy(mSamples.begin() + at, mSamples.begin() + at + first, out);
        std::copy(mSamples.begin(), mSamples.begin() + (count - first), out + first);
        mTail.store(tail + count, std::memory_order_release);
    }

private:
    std::vector<float> mSamples;
    SpscQueue<PassAudioBlock, 4096> mBlocks;
    int64_t mHead = 0;               // the writer's alone
    std::atomic<int64_t> mTail{0};   // how far the reader has come
};
