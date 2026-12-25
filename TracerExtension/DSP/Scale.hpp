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
    // Live mode works the key out from what's sung (LiveCorrector).
    Auto,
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
 The keys a set of chosen notes (bit 0 = C) belongs to, so the UI can name
 them. Each result is the tonic plus 16 times its scale type. Keys whose
 scale is exactly the chosen notes come first (major before minor, then
 harmonic minor and the pentatonics and blues); the modes are left out
 because they share their notes with a major key. With no exact match, the
 major, minor and harmonic minor keys that hold every chosen note with the
 fewest notes left over. Fewer than three notes name nothing.
 */
inline int matchKeys(uint16_t mask, int* out, int maxCount) {
    mask &= kAllNotes;
    int chosen = 0;
    for (int bit = 0; bit < 12; ++bit) {
        chosen += (mask >> bit) & 1;
    }
    if (chosen < 3 || maxCount <= 0) {
        return 0;
    }
    static constexpr int exactTypes[] = {Major, Minor, HarmonicMinor, MajorPentatonic, MinorPentatonic, Blues};
    int count = 0;
    for (int type : exactTypes) {
        for (int key = 0; key < 12 && count < maxCount; ++key) {
            if (pitchClassMask(key, type, 0) == mask) {
                out[count++] = key + 16 * type;
            }
        }
    }
    if (count > 0) {
        return count;
    }
    static constexpr int containingTypes[] = {Major, Minor, HarmonicMinor};
    int fewestExtra = 13;
    for (int type : containingTypes) {
        for (int key = 0; key < 12; ++key) {
            const uint16_t keyMask = pitchClassMask(key, type, 0);
            if ((keyMask & mask) != mask) {
                continue;
            }
            int extra = 0;
            for (int bit = 0; bit < 12; ++bit) {
                extra += ((keyMask & ~mask) >> bit) & 1;
            }
            if (extra < fewestExtra) {
                fewestExtra = extra;
                count = 0;
            }
            if (extra == fewestExtra && count < maxCount) {
                out[count++] = key + 16 * type;
            }
        }
    }
    return count;
}

}  // namespace scale
