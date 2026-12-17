---
priority: p3
components: [TracerExtension/Editor/TracerEditor.swift, TracerExtension/DSP/TimelineAudio.hpp]
---
# Keep recordings right when the host sample rate changes

## Objective
Saved sessions store audio at the sample rate it was recorded at. If the host later runs at another rate, recorded audio currently plays at the wrong speed and pitch.

## Requirements
- On restore (and when `allocateRenderResources` sees a new rate), resample stored takes to the current rate off the render thread.

## Acceptance criteria
- A session recorded at 44.1 kHz plays at the same pitch and timing at 48 kHz.
