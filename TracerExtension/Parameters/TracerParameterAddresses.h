#pragma once

#include <AudioToolbox/AUParameters.h>

typedef NS_ENUM(AUParameterAddress, TracerParameterAddress) {
    gateThreshold = 0,
    sensitivity = 1,
    pitchBendEnable = 2,
    // Read-only meters that mirror the kernel's live analysis for the UI;
    // never written by a host.
    detectedNote = 3,
    detectedFrequency = 4,
    noteActive = 5,
    // 0 = Record, 1 = Play, 2 = Live (see TracerDSPKernel).
    mode = 6,
    // Live correction.
    liveKey = 7,
    liveScale = 8,
    retuneSpeed = 9,
    humanize = 10,
    formant = 11,
    lowLatency = 12,
    // The Custom scale's notes, C to B; keep them consecutive.
    scaleNoteC = 13,
    scaleNoteCSharp = 14,
    scaleNoteD = 15,
    scaleNoteDSharp = 16,
    scaleNoteE = 17,
    scaleNoteF = 18,
    scaleNoteFSharp = 19,
    scaleNoteG = 20,
    scaleNoteGSharp = 21,
    scaleNoteA = 22,
    scaleNoteASharp = 23,
    scaleNoteB = 24,
    // With no key held on the MIDI input: 0 = snap to the scale, 1 = pass
    // the pitch through as sung.
    midiFallback = 25,
    // Input: what the pitch detector hears in Capture (never the audio
    // that plays back).
    inputLowCut = 26,
    inputHighCut = 27,
    lowestNote = 28,
    highestNote = 29,
    // Read-only meter: the level the detector hears, in dB.
    inputLevel = 30,
    // Capture only adds notes where there are none; off, it replaces them.
    keepNotes = 31,
    // How what the detector hears in Capture is cut into notes.
    noteSplit = 32,
    minimumNote = 33,
    joinGaps = 34,
    // Live correction: the singer's range, to settle close calls between octaves.
    voiceLowest = 35,
    voiceHighest = 36
};
