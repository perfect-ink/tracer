# Vocal pitch editor

Tracer records a vocal on the host timeline, traces its notes, and lets the person edit them on a piano roll, Melodyne style. Playback re-renders the recorded vocal with the edits applied. The live pitch-to-MIDI output from before still works while recording.

## What it does

- **Modes** (`mode` parameter, automatable):
  - **Record**: audio passes through unchanged and the detected pitch goes out as MIDI. While the host transport runs, Tracer records the audio, its pitch curve (one value per 256-sample hop) and the traced notes at their timeline positions. Recording over a stretch replaces its audio and the notes sung there.
  - **Play**: while the transport runs, the recorded parts of the timeline are replaced by the recording rendered through the edits, and the edited notes go out as MIDI. Anything not recorded passes through. No latency is added in either mode.
- **Notes** have a sung range (source) and a playing range (destination). Each note's controls: pitch (drag), Pitch Center (pull its average tuning onto the note), Pitch Drift (flatten the wobble around the average), Gain, Formant (±12 st) and its length (stretch by dragging an edge).
- **Piano roll** (`PianoRollView`): drag a note to move it (semitone snap; Option for fine pitch), drag an edge to time-stretch, click / Shift-click / box-drag to select, double-click to split, Delete to remove, Command-A to select all. Toolbar: split at playhead, merge, delete, zoom, Export MIDI, Clear (asks first). Each note shows the pitch curve as it will play; a dashed outline marks where a moved note was sung. The grid follows the host tempo. A strip at the top marks recorded time (red while recording).
- **Export MIDI** writes a Standard MIDI File (format 0, 480 ppq) at the host tempo.
- **Saving**: notes, recorded regions, the audio (16-bit) and the pitch curve are saved in the plugin's `fullState` under `TracerSession`, so they come back when the project reopens.
- **Standalone app**: Record, Play (loops the last recording) and Stop buttons drive a small transport, and the plugin's editor is shown in the window. The output is muted while recording so the mic can't feed back.

## How it works

- `TimelineAudio.hpp`: recorded audio and pitch curve in 64k-sample chunks, allocated by the main thread ahead of the playhead (`TracerDSPKernel::maintainStorage`) so the render thread never allocates. Up to about 93 minutes at 48 kHz.
- `NoteTracer.hpp`: turns `NoteStateMachine`'s note on/off decisions into timeline notes and sends them to the main thread through a lock-free queue (`SpscQueue` in `EditModel.hpp`).
- `EditModel.hpp`: the edit snapshot the render thread plays (`TracerNoteData`, `TracerRegionData`), the source-time map that time-stretches notes and the gaps between them, and a triple buffer (`SnapshotExchange`) for handing snapshots over without locks.
- `PsolaRenderer.cpp`: time-domain PSOLA over the random-access recording. Synthesis marks one target period apart in output time; each takes a two-period Hann grain around the nearest pitch peak at its source time. Pitch, gain and formant changes glide over 15 ms.
- `Editor/TracerEditor.swift`: the main-thread model. Polls the kernel 30 times a second, applies edits, publishes snapshots, saves and restores the session. `Editor/TracedNote.swift` holds the note maths (move, stretch, split, merge, played pitch); `Editor/MIDIFileWriter.swift` writes the MIDI file.
- The host transport comes from `AUAudioUnit.transportStateBlock`, read once per render cycle (`TracerDSPKernel::beginRenderCycle`). Without one, the timeline free-runs.

## Tests

- `make test` builds and runs `Tests/TracerDSPTests.cpp` (plain C++, no Xcode): timeline storage, the edit model and time map, the triple buffer and queue, note tracing, and the renderer (keeps pitch and level unedited, shifts ±semitones, centre correction, time stretch, live pass-through).
- The Swift side (editor model, piano roll, saving, MIDI export, standalone transport) has no automated tests and has not been compiled or run yet; check with `make dev`.

## Known limits

- Per-note edits are document data, not AU parameters, so they aren't automatable (as in Melodyne).
- No undo yet ([backlog](../backlog/undo-note-edits.md)).
- Notes split wherever the detected semitone changes, so wide vibrato can produce extra notes; merge them.
- Recorded audio assumes the host sample rate doesn't change ([backlog](../backlog/resample-on-sample-rate-change.md)).
- Large sessions make large plugin states (about 5.5 MB per recorded minute at 48 kHz).

## History

- Implemented 2026-12-17: recording, note tracing, piano-roll editing, PSOLA playback, saving and MIDI export (phase 1). Not deployed or released. C++ unit tests pass on Linux; the Swift and Xcode build was not verified in this session.
- Not implemented yet: live Auto-Tune mode, MIDI-controlled target, key detection, vibrato and transition controls, drawing the curve, quantize, throat modelling and harmonies. See `docs/backlog/`.
