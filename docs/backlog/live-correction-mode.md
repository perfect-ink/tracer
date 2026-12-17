---
priority: p1
components: [TracerExtension/DSP, TracerExtension/UI]
---
# Live correction mode (Auto-Tune style)

## Objective
A third mode, Live, that corrects the incoming vocal in real time without recording it first, like Auto-Tune.

## Requirements
- Key and scale snap: pick a key and a scale (major, minor, chromatic and the common modes); detected pitch snaps to the nearest note in the scale.
- Custom scales: each of the 12 notes can be switched on or off.
- Retune Speed knob, from natural (slow, ~400 ms) to instant (0 ms).
- Humanize knob: sustained notes get a slower retune than short ones, so held notes keep some natural movement.
- Formant knob (preserve by default, shift ±12 st) using the PSOLA formant read already in `PsolaRenderer`.
- A low-latency tracking toggle that trades pitch-detection accuracy for a smaller window, for live use.
- Port Stacker's streaming `EpochTracker` and `PsolaVoice` (perfect-ink/Stacker `Source/DSPCore/Shifting/`) for streaming input; report the added latency to the host (`AUAudioUnit.latency`).
- Every control is an AU parameter (automatable, saved with presets). Continuous ones are Volta knobs.

## Acceptance criteria
- A sung note 30 cents sharp comes out on pitch with Retune Speed at 0 ms (unit test on a synthetic tone, like `testRendererCorrection`).
- Notes outside the scale snap to the nearest scale note.
- The host compensates the reported latency; Record and Play modes keep zero latency.
