---
priority: p2
depends_on: [live-correction-mode.md]
components: [TracerExtension/Editor, TracerExtension/UI]
---
# Key detection

## Objective
Suggest the key and scale from the traced notes, so the person doesn't have to know it.

## Requirements
- Build a duration-weighted pitch-class histogram from the traced notes and match it against major and minor key profiles (Krumhansl-Schmuckler).
- A "Detect" button next to the key picker sets the key and scale; the person can still change them.

## Acceptance criteria
- Notes of a C major scale detect C major; notes of A natural minor with a weighted A detect A minor (unit tests).
