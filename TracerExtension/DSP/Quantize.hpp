#pragma once

#include <algorithm>
#include <cmath>

/*
 Quantize, Melodyne's Quantize Time: moves a note's start towards the
 nearest grid line by an amount. The note keeps its end (and is
 time-stretched to fit) unless keepLength moves the end with it.
 Pure functions, so the editor and the tests share them.
 */
struct QuantizedSpan {
    double start = 0.0;
    double end = 0.0;
};

// Seconds per grid step: `division` is the note value (4 = quarter notes,
// 16 = sixteenths) at `tempo` beats per minute, one beat a quarter note.
inline double quantizeGridSeconds(double tempo, int division) {
    const double beat = 60.0 / std::max(20.0, tempo);
    return beat * 4.0 / (double)std::max(1, division);
}

// The grid line nearest `seconds` (the grid starts at 0, the song's start).
inline double snapToGrid(double seconds, double grid) {
    return grid > 0.0 ? std::round(seconds / grid) * grid : seconds;
}

inline QuantizedSpan quantizeSpan(double start, double end, double grid, double amount, bool keepLength,
                                  double minimumLength) {
    amount = std::clamp(amount, 0.0, 1.0);
    QuantizedSpan span;
    span.start = std::max(0.0, start + amount * (snapToGrid(start, grid) - start));
    span.end = keepLength ? span.start + (end - start) : std::max(end, span.start + minimumLength);
    return span;
}
