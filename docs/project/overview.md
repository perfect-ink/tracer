## Overview

Tracer is a macOS Audio Unit (AUv3) vocal pitch editor: it detects pitch and turns it into MIDI notes, records the vocal and its notes on the host timeline, and plays it back with the person's note edits (see [vocal_pitch_editor.md](../features/vocal_pitch_editor.md)). A SwiftUI host app loads the extension. The DSP is C++ (YIN pitch detection and a note state machine) and the AU, parameters and UI are Swift. Building needs macOS 14+ and full Xcode.

### Commands

- `make setup`: install XcodeGen if missing and generate `Tracer.xcodeproj` from `project.yml`.
- `make dev`: regenerate, delete the previous Debug build, build into `build/Debug`, and open `Tracer.app`.
- `make build`: Release build into `build/Release`.
- `make open` / `make close`: open the Debug app, or quit it.
- `make install` / `make reinstall` / `make install-open`: install the Release app into `/Applications` (and open it).
- `make uninstall`: quit the app, then unregister and delete it and its plugin, including the copies in `build/` and any Tracer bundle in the `Audio/Plug-Ins` folders (`sudo` asks for a password if needed).
- `make help`: list every target.
- `make clean`: remove `build/`.
- `make rules` / `make rules-check`: sync or check the shared rules in `docs/rules/`.
- `make test`: build and run the DSP unit tests in `Tests/` with the system C++ compiler, then the Live script's tests with `python3`, and on a Mac the Swift tests (the note model, `EditState`, and the messages that move the playhead, `MachineControl`) with `swiftc`.
- `make live-script`: copy the script that lets Tracer move Live's playhead into Live's User Library (`LIVE_LIBRARY=path` if it isn't in `~/Music/Ableton`).

Most of the Swift code has no tests. Check those changes with `make dev` by loading the AU in the host app (or a DAW).

### Layout

- `TracerExtension/DSP/`: realtime pitch detection (`YinPitchDetector`), note tracking (`NoteStateMachine`, `NoteTracer`), whole-take tracking (`PitchTrack`, `OfflineTracer`), the recorded timeline (`TimelineAudio`), the edit model (`EditModel`), PSOLA playback (`PsolaRenderer`), the second detector that marks doubtful octaves (`SwiftF0`, `OctaveCheck`), live correction (`LiveCorrector`, `StreamingPsola`, `Scale`), MIDI helpers, and the DSP kernel. Everything here except the kernel builds without Apple frameworks, so `make test` can cover it.
- `TracerExtension/Editor/`: the main-thread note model, saving and MIDI export.
- `TracerExtension/Parameters/`: parameter addresses and the Swift parameter tree.
- `TracerExtension/UI/`: the plugin's SwiftUI views.
- `TracerExtension/Common/`: AU plumbing (audio unit, buffered bus, view controller, parameter UI helpers).
- `TracerApp/`: the standalone host, with an audio engine harness, a small record/play transport, the plugin's view and a virtual MIDI output.
- `LiveScript/`: the Ableton Live control surface script (Python 3.7) that moves Live's playhead for Tracer.
- `Tests/`: plain C++ unit tests for the DSP, Python ones for the Live script, and Swift ones for `EditState` and `MachineControl`.
- `scripts/`: `export_swiftf0.py`, which writes the second detector's weights; only needed to update them.
- `project.yml`: source of truth for targets and build settings. The `.xcodeproj` is generated from it.
