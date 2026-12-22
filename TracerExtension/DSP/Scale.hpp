#pragma once

#include <array>
#include <cmath>
#include <cstdint>

/*
 Key and scale for live correction. A scale is a 12-bit mask of the pitch
 classes it allows, bit 0 = C. The scale types are stored relative to their
 root and rotated by the key; Custom uses the person's own mask as is.

 The order of ScaleType matches the Scale parameter's value strings in
 Parameters.swift; append new types at the end so saved presets keep their
 meaning.
 */
namespace scale {

enum ScaleType : int {
    Chromatic = 0,
    Major,
    Minor,
    HarmonicMinor,
    Dorian,
    Phrygian,
    Lydian,
    Mixolydian,
    Locrian,
    MajorPentatonic,
    MinorPentatonic,
    Blues,
    Custom,
    kScaleTypeCount
};

constexpr uint16_t kAllNotes = 0x0FFF;

// Intervals from the root, as a mask with bit 0 = root.
inline uint16_t intervalsOf(int type) {
    auto mask = [](std::initializer_list<int> steps) {
        uint16_t bits = 0;
        for (int step : steps) {
            bits |= (uint16_t)(1u << step);
        }
        return bits;
    };
    switch (type) {
        case Major: return mask({0, 2, 4, 5, 7, 9, 11});
        case Minor: return mask({0, 2, 3, 5, 7, 8, 10});
        case HarmonicMinor: return mask({0, 2, 3, 5, 7, 8, 11});
        case Dorian: return mask({0, 2, 3, 5, 7, 9, 10});
        case Phrygian: return mask({0, 1, 3, 5, 7, 8, 10});
        case Lydian: return mask({0, 2, 4, 6, 7, 9, 11});
        case Mixolydian: return mask({0, 2, 4, 5, 7, 9, 10});
        case Locrian: return mask({0, 1, 3, 5, 6, 8, 10});
        case MajorPentatonic: return mask({0, 2, 4, 7, 9});
        case MinorPentatonic: return mask({0, 3, 5, 7, 10});
        case Blues: return mask({0, 3, 5, 6, 7, 10});
        default: return kAllNotes;
    }
}

// The allowed pitch classes (bit 0 = C) for a key (0 = C) and scale type.
inline uint16_t pitchClassMask(int key, int type, uint16_t customMask) {
    if (type == Custom) {
        return (uint16_t)(customMask & kAllNotes);
    }
    const uint16_t intervals = intervalsOf(type);
    key = ((key % 12) + 12) % 12;
    return (uint16_t)(((intervals << key) | (intervals >> (12 - key))) & kAllNotes);
}

inline bool allows(uint16_t mask, int midiNote) {
    return (mask >> (((midiNote % 12) + 12) % 12)) & 1u;
}

/*
 The allowed note nearest to a fractional MIDI pitch. Ties go to the lower
 note. With an empty mask there is nothing to snap to, so the pitch is
 returned unchanged.
 */
inline double nearestNote(double pitch, uint16_t mask) {
    if ((mask & kAllNotes) == 0) {
        return pitch;
    }
    const int base = (int)std::floor(pitch);
    double best = pitch;
    double bestDistance = 1.0e9;
    for (int offset = -6; offset <= 7; ++offset) {
        const int note = base + offset;
        if (!allows(mask, note)) {
            continue;
        }
        const double distance = std::fabs((double)note - pitch);
        if (distance < bestDistance - 1.0e-9) {
            bestDistance = distance;
            best = (double)note;
        }
    }
    return best;
}

/*
 The note `steps` scale degrees above (or, negative, below) `note`, for
 harmonies: from A3 in C major, 2 steps up is C4 (a third) and 7 is A4 (an
 octave). A note outside the scale counts its first step from the nearest
 scale notes beside it. An empty mask counts semitones.
 */
inline int noteAtStep(int note, int steps, uint16_t mask) {
    if ((mask & kAllNotes) == 0) {
        mask = kAllNotes;
    }
    const int direction = steps >= 0 ? 1 : -1;
    for (int taken = 0; taken != steps;) {
        note += direction;
        if (allows(mask, note)) {
            taken += direction;
        }
    }
    return note;
}

}  // namespace scale
