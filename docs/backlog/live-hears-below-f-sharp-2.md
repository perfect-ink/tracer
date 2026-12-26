---
priority: p2
components: [LiveCorrector]
---
# Hear low notes in Live mode without Low Latency

Live mode without Low Latency listens to 1,024 samples at a time, and YIN needs two whole cycles, so at 48 kHz it can't hear anything below 94 Hz (F#2). A synthetic E2 (82 Hz) is heard as 42.3, about F#2, instead of 40. Low Latency has a longer window and hears it. Found on 2026-12-26 while testing the voice range.

## Requirements

- Live hears down to at least E2 at 44.1, 48 and 96 kHz. At 96 kHz the same 1,024 samples only reach 188 Hz, so the window has to follow the sample rate.
- Until a pitch can be heard, it counts as unvoiced rather than as the lowest one that fits.
- The reported latency still matches what it adds.

## Acceptance criteria

- `testLiveLatency`'s notes, which start at E2, pass in both settings.
- Octave errors and leap times on the synthetic voices don't get worse.
