---
priority: p2
depends_on: [live-correction-mode.md]
components: [TracerExtension/DSP]
---
# MIDI-controlled target

## Objective
In Live mode, notes played into Tracer's MIDI input set the pitch the vocal snaps to, instead of the scale.

## Requirements
- Accept MIDI input on the AU (`AUAudioUnit` MIDI input, `kAudioUnitType_MusicEffect` already allows it).
- While a key is held, the target is that note; with no key held, fall back to the scale (or pass through, as a parameter).
- Last-note priority for overlapping keys.

## Acceptance criteria
- Holding E3 while a tone at A3 plays makes the output E3 (unit test with synthetic MIDI events).
