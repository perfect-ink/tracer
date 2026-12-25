---
priority: p2
components: [TracerExtension/DSP/YinPitchDetector.cpp, TracerExtension/DSP/LiveCorrector.cpp]
---

# Stop Live mode jumping an octave on "ee" vowels

## Objective

When the second harmonic of a sung note falls on a strong formant (an "ee" near D3, for example), Live mode's pitch detector can hear the note an octave high and flip between the two. The corrected sound is rough there, with and without Low Latency. Tracing a whole take already avoids this by weighing the pitch over time.

Seen on a synthetic "ee" (formants at 300, 2300 and 3000 Hz) at MIDI note 50.3 with vibrato: the pitch was an octave off in 715 of 1,275 readings without Low Latency, and 331 with it.

## Requirements

- Live correction keeps to one octave through a held note, without adding delay.
- Real octave leaps are still followed quickly.

## Acceptance criteria

- A test with that voice has no octave errors in either setting, and one with a sung octave leap follows it within 50 ms.
- The other live correction tests still pass.
