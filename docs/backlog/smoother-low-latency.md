---
priority: p3
components: [TracerExtension/DSP/StreamingPsola.hpp]
---

# Smoother sound with Low Latency on

## Objective

Live mode with Low Latency still has a few rough moments on high voices: grains are placed on whole samples and locked to the strongest peak, which can flip between two similar peaks. `GrainAligner` (`PsolaGrain.hpp`) fixed both for Play and for Live without Low Latency.

## Requirements

- Place grains between samples, and line each one up with the grain before it using only input already heard.
- Keep the 5 ms delay and the cost per sample low enough for a live buffer.

## Acceptance criteria

- A test like `testRendererSmoothness` passes for `StreamingPsola` on a low and a high voice.
