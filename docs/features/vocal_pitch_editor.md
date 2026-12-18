# Vocal pitch editor

Tracer records a vocal on the host timeline, traces its notes, and lets the person edit them on a piano roll, Melodyne style. Playback re-renders the recorded vocal with the edits applied. Live mode corrects a vocal in real time instead, Auto-Tune style. The live pitch-to-MIDI output from before still works while recording.

## What it does

- **Modes** (`mode` parameter, automatable):
  - **Record**: audio passes through unchanged and the detected pitch goes out as MIDI. While the host transport runs, Tracer records the audio, its pitch curve (one value per 256-sample hop) and the traced notes at their timeline positions. Recording over a stretch replaces its audio and the notes sung there.
  - **Play**: while the transport runs, the recorded parts of the timeline are replaced by the recording rendered through the edits, and the edited notes go out as MIDI. Anything not recorded passes through. Neither mode adds latency.
  - **Live**: the incoming vocal is corrected in real time, without recording. Controls (all AU parameters, in the `live` group): Key, Scale (chromatic, major, minor, harmonic minor, the modes, major and minor pentatonic, blues, or Custom), a row of 12 notes (lit where the scale allows them; clicking one turns the scale into a Custom copy with that note switched), Retune Speed (0 ms instant to 400 ms natural), Humanize (0–100%: held notes retune up to 400 ms slower after their first 100 ms, so sustained notes keep their movement), Formant (±12 st; 0 keeps the sung formants) and Low Latency. **Detect** sets the key and scale from the traced notes (Krumhansl-Schmuckler profiles over how long each pitch class plays, `KeyDetector.hpp`), so Record or Import a take first. The output runs 1536 samples late (768 with Low Latency), which the AU reports as `latency` so the host can compensate. Bypass keeps that delay so compensation stays right.
- **Notes** have a sung range (source) and a playing range (destination). Each note's controls: pitch (drag), Pitch Center (pull its average tuning onto the note), Pitch Drift (flatten the wobble around the average), Gain, Formant (±12 st) and its length (stretch by dragging an edge).
- **Piano roll** (`PianoRollView`): drag a note to move it (semitone snap; Option for fine pitch), drag an edge to time-stretch, click / Shift-click / box-drag to select, double-click to split, Delete to remove, Command-A to select all. Toolbar: split at playhead, merge, delete, zoom, Export MIDI, Clear (asks first). Each note shows the pitch curve as it will play; a dashed outline marks where a moved note was sung. The grid follows the host tempo. A strip at the top marks recorded time (red while recording).
- **Import Audio** traces a vocal that's already recorded (any file AVFoundation reads: WAV, AIFF, MP3, M4A and so on). The file is mixed to mono, converted to the host's sample rate and placed on the timeline. Before tracing, a sheet offers Low Cut (20 Hz–1 kHz, 24 dB/oct; 20 Hz is off) and High Cut (1–20 kHz; 20 kHz is off) filters, which only clean up what the detector hears, a Gate (starting from Record mode's), and Legato (0–500 ms: notes separated by gaps up to this long are joined; 0 is off). The sheet also sets where the file goes (Song Start or the Playhead), whether its notes Replace or are Added to the notes already sung over that stretch, a note range (pitches outside it, such as breaths and squeaks, are ignored; C2–C7 by default), a Min Length (60 ms–1 s; shorter notes are dropped), and Notes only (the notes are traced but the audio isn't stored, for a MIDI export that keeps the project small; those notes don't play back audio). Everything but the gate is remembered for next time. Notes are then traced as Record mode would trace them, and the audio, unfiltered, plays back with edits like a recorded take. With audio, importing replaces the audio recorded over that stretch (even when adding notes, the older notes there then play the new audio). A spinner shows while it traces; long files take a few seconds.
- **Export MIDI** writes a Standard MIDI File (format 0, 480 ppq) at the host tempo.
- **Saving**: notes, recorded regions, the audio (16-bit) and the pitch curve are saved in the plugin's `fullState` under `TracerSession`, so they come back when the project reopens.
- **Standalone app**: Record, Play (loops the last recording) and Stop buttons drive a small transport, and the plugin's editor is shown in the window. The output is muted while recording so the mic can't feed back.

## How it works

- `TimelineAudio.hpp`: recorded audio and pitch curve in 64k-sample chunks, allocated by the main thread ahead of the playhead (`TracerDSPKernel::maintainStorage`) so the render thread never allocates. Up to about 93 minutes at 48 kHz.
- `NoteTracer.hpp`: turns `NoteStateMachine`'s note on/off decisions into timeline notes and sends them to the main thread through a lock-free queue (`SpscQueue` in `EditModel.hpp`).
- `EditModel.hpp`: the edit snapshot the render thread plays (`TracerNoteData`, `TracerRegionData`), the source-time map that time-stretches notes and the gaps between them, and a triple buffer (`SnapshotExchange`) for handing snapshots over without locks.
- `PsolaRenderer.cpp`: time-domain PSOLA over the random-access recording. Synthesis marks one target period apart in output time; each takes a two-period Hann grain around the nearest pitch peak at its source time. Pitch, gain and formant changes glide over 15 ms.
- `LiveCorrector.cpp`: Live mode. Every hop (a quarter of the 1024-sample analysis window, or 512 with Low Latency) it runs YIN, picks the nearest note the scale allows (`Scale.hpp`), and eases a pitch shift towards it with a one-pole filter set by Retune Speed and Humanize. A streaming PSOLA pass applies the shift over a ring of recent input. It needs half a window to know the pitch at a mark and a grain past it (more when formants are raised), so it runs one and a half windows late. The kernel prepares both window sizes up front, so switching Low Latency never allocates on the render thread. `PsolaGrain.hpp` holds the peak search and grain code it shares with `PsolaRenderer`.
- `OfflineTracer.hpp`: Import Audio's tracer. It runs the same hop analysis (`HopAnalysis.hpp`, shared with Record mode and Live mode), `NoteStateMachine` and `NoteTracer` over a whole file and returns the events and pitch curve Record mode would have produced. `Editor/AudioImport.swift` decodes the file and runs it off the main thread; `TracerEditor.importAudio(from:)` loads the audio and curve into the timeline and replays the events.
- `Editor/TracerEditor.swift`: the main-thread model. Polls the kernel 30 times a second, applies edits, publishes snapshots, saves and restores the session. `Editor/TracedNote.swift` holds the note maths (move, stretch, split, merge, played pitch); `Editor/MIDIFileWriter.swift` writes the MIDI file.
- The host transport comes from `AUAudioUnit.transportStateBlock`, read once per render cycle (`TracerDSPKernel::beginRenderCycle`). Without one, the timeline free-runs.

## Tests

- `make test` builds and runs `Tests/TracerDSPTests.cpp` (plain C++, no Xcode): timeline storage, the edit model and time map, the triple buffer and queue, note tracing, offline tracing of an imported take (two notes found at the right times and pitches, curve filled, silence unvoiced; legato joins gaps, a low cut removes hum, the gate, note range, minimum length), the renderer (keeps pitch and level unedited, shifts ±semitones, centre correction, time stretch, live pass-through), scales, key detection (C major, A minor with a weighted A, G major), and live correction (a note 30 cents sharp comes out in tune at 0 ms, out-of-scale notes snap to the nearest scale note, slow retune and Humanize timing, formant shift keeps pitch, latency in both window sizes).
- The Swift side (editor model, piano roll, saving, MIDI export, standalone transport) has no automated tests and has not been compiled or run yet; check with `make dev`.

## Known limits

- Per-note edits are document data, not AU parameters, so they aren't automatable (as in Melodyne).
- No undo yet ([backlog](../backlog/undo-note-edits.md)).
- Notes split wherever the detected semitone changes, so wide vibrato can produce extra notes; merge them.
- Recorded audio assumes the host sample rate doesn't change ([backlog](../backlog/resample-on-sample-rate-change.md)).
- Low Latency can't follow pitches below about 190 Hz at 48 kHz (lower voices should leave it off).
- Live mode reports its latency change to the host when the Mode or Low Latency parameter is set from the UI or host; a change made by sample-accurate automation inside a render cycle isn't announced.
- Live mode uses Tracer's own streaming PSOLA rather than a port of Stacker's `EpochTracker` and `PsolaVoice`; the two share the same approach.
- Large sessions make large plugin states (about 5.5 MB per recorded minute at 48 kHz).

## History

- Implemented 2026-12-17: recording, note tracing, piano-roll editing, PSOLA playback, saving and MIDI export (phase 1). Not deployed or released. C++ unit tests pass on Linux; the Swift and Xcode build was not verified in this session.
- Implemented 2026-12-18: key detection (Detect button in Live mode). C++ tests pass; Swift not yet built.
- Implemented 2026-12-18: Import Audio, with placement, replace or add, filters, gate, legato, note range, minimum length and notes-only options (trace an existing vocal file, then Export MIDI). C++ tests pass on Linux; the Swift import hasn't been built or tried on a Mac yet.
- Implemented 2026-12-18: Live mode (key and scale snap, custom scales, Retune Speed, Humanize, Formant, Low Latency, reported latency). C++ tests pass on Linux (g++ and clang++); the Swift UI and host latency compensation have not been built or checked on a Mac yet.
- Not implemented yet: MIDI-controlled target, vibrato and transition controls, drawing the curve, quantize, throat modelling and harmonies. See `docs/backlog/`.
