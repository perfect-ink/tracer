---
priority: p2
components: [TracerExtension/Editor, TracerExtension/UI]
---
# Quantize note timing to the grid

## Objective
Move note starts (and optionally ends) onto the host's beat grid, with an amount, like Melodyne's Quantize Time macro.

## Requirements
- Grid from the host tempo (`TracerDSPKernel::hostTempo`) and a grid size menu (1/4, 1/8, 1/16, 1/32).
- Quantize the selected notes (or all) by an amount from 0% to 100%; notes are time-stretched to keep their ends unless "keep length" is on.
- Also snap note drags to the grid while a modifier is held.

## Acceptance criteria
- At 100%, every quantized note start lands on the grid (unit test on the pure quantize function in `TracedNote`).
