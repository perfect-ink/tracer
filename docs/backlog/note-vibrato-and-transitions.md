---
priority: p2
components: [TracerExtension/DSP/PsolaRenderer.cpp, TracerExtension/Editor, TracerExtension/UI/NoteControlsView.swift]
---
# Per-note vibrato and transition controls

## Objective
Split today's single Pitch Drift control into Melodyne-style drift (slow wander) and vibrato (fast modulation), and let the person shape the slide into each note.

## Requirements
- Separate the sung curve into a slow component (low-pass, ~3 Hz) and vibrato (the rest). Drift flattens the slow part only; a Vibrato knob scales the fast part from 0% to 200%.
- A Transition knob per note sets how long the pitch glides in from the previous note (replacing the fixed 15 ms glide in `PsolaRenderer::kGlideSeconds` at note starts).
- Both are saved with the note (`TracedNote`, `TracerNoteData`) and drawn in the piano roll curve.

## Acceptance criteria
- A tone with 6 Hz vibrato keeps its vibrato at Drift 100% and loses it at Vibrato 0% (unit tests).
