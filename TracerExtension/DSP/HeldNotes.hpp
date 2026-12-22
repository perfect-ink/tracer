#pragma once

#include <array>
#include <cstdint>

/*
 HeldNotes

 The keys held on Tracer's MIDI input, newest last, so Live mode can pull the
 vocal to the most recently pressed one (last-note priority, as on a mono
 synth): releasing it falls back to the key held before it. Fixed size and
 allocation-free, so the render thread owns it.
 */
class HeldNotes {
public:
    static constexpr int kMaxHeld = 16;

    void noteOn(int note) {
        if (note < 0 || note > 127) {
            return;
        }
        noteOff(note);
        if (mCount == kMaxHeld) {
            // Forget the oldest key rather than the newest.
            for (int i = 1; i < mCount; ++i) {
                mNotes[(size_t)(i - 1)] = mNotes[(size_t)i];
            }
            --mCount;
        }
        mNotes[(size_t)mCount++] = (uint8_t)note;
    }

    void noteOff(int note) {
        int kept = 0;
        for (int i = 0; i < mCount; ++i) {
            if (mNotes[(size_t)i] != note) {
                mNotes[(size_t)kept++] = mNotes[(size_t)i];
            }
        }
        mCount = kept;
    }

    void clear() { mCount = 0; }

    // The newest held key, or -1 when none is held.
    int current() const { return mCount > 0 ? mNotes[(size_t)(mCount - 1)] : -1; }

    /*
     Applies one MIDI 1.0 channel message on any channel: note on (velocity 0
     counts as note off), note off, and the all-notes-off and all-sound-off
     controllers. Anything else is ignored.
     */
    void handleMidi(uint8_t status, uint8_t data1, uint8_t data2) {
        switch (status & 0xF0) {
            case 0x90:
                if (data2 > 0) {
                    noteOn(data1 & 0x7F);
                } else {
                    noteOff(data1 & 0x7F);
                }
                break;
            case 0x80:
                noteOff(data1 & 0x7F);
                break;
            case 0xB0:
                if (data1 == 120 || data1 == 123) {
                    clear();
                }
                break;
            default:
                break;
        }
    }

private:
    std::array<uint8_t, kMaxHeld> mNotes{};
    int mCount = 0;
};
