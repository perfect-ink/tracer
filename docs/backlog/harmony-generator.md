---
priority: p3
components: [TracerExtension/DSP]
---
# Harmony generator

## Objective
Generate backing harmonies from the traced or live vocal, building on Stacker (perfect-ink/Stacker), which already does diatonic thirds, fifths and octaves with PSOLA.

## Requirements
- Decide with Alex whether this lives in Tracer or stays in Stacker with a shared DSP library; don't fork Stacker's engine without that decision.
- If in Tracer: up to two harmony voices at scale intervals, with level and pan per voice.

## Acceptance criteria
- A third above A3 in C major plays C4 (unit test).
