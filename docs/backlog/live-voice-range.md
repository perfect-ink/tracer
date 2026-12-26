---
priority: p4
components: [LiveCorrector, live controls]
---
# Give Live mode the singer's range

Live mode has to decide each pitch at once, so it sometimes hears a note an octave off. If it knew roughly how low and high the person sings, it could pick the likelier octave.

Measured on 2026-12-26 on one real vocal, choosing between octaves inside a given range:

- Readings an octave low fell from 808 to 586 with a range of MIDI 45 to 81, and on the low backing part from 221 to 16.
- Readings an octave high fell from 426 to 222 with 48 to 78, and hardly at all (424) with 45 to 81.
- Leaps were followed as fast as before. A range that's too tight (48 to 72) lost real leaps.

This is the best case: the ranges came from notes already found in the recording.

The same idea doesn't help captures. Now that the tracer checks harmonics, a range either changes almost nothing or drops real singing, so it was left out there.

## Requirements

- A Live control for the voice's range, such as Low, Medium, High and Any (the default). It can't be Note Detection's Lowest and Highest Note, which never affect the sound.
- A new parameter address, added at the end.
- Inside the range nothing changes when only one octave fits, and singing outside it is still followed.

## Acceptance criteria

- With Any, Live mode sounds exactly as before.
- With a fitting range, octave errors fall on the synthetic voices and no more real leaps are lost than before.
- `docs/features/vocal_pitch_editor.md` describes the control.
