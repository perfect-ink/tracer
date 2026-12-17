---
priority: p3
depends_on: [note-vibrato-and-transitions.md]
components: [TracerExtension/UI/PianoRollView.swift, TracerExtension/DSP]
---
# Draw the pitch curve by hand

## Objective
A pitch tool that lets the person draw the pitch curve over a note, like Melodyne's Pitch Modulation tool in free mode.

## Requirements
- A tool toggle in the toolbar (pointer / pencil). With the pencil, dragging over a note replaces the target curve under the pointer.
- The drawn curve is stored per note (hop resolution) and overrides the computed target in `PsolaRenderer`.
- A way to reset a note back to its traced curve.

## Acceptance criteria
- Drawing a flat line at B3 over a note sung at A3 plays B3 (unit test on the renderer with a drawn curve).
