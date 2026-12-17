---
priority: p3
components: [TracerExtension/DSP]
---
# Throat length and character modelling

## Objective
A creative "throat" control like Auto-Tune's Throat Length, plus a few character presets, for changing the voice's size.

## Requirements
- Throat knob (50% to 150%) that scales the formant read independently of pitch, with smoothing; can reuse the PSOLA formant ratio.
- A small set of character presets (deeper, younger, robotic with 0 ms retune) built from existing parameters.

## Acceptance criteria
- Throat at 100% leaves audio unchanged; other values move the spectral envelope (unit test comparing spectral centroids).
