---
priority: p5
---
# Check Tracer in Logic Pro

Parked on 2026-12-25 at the user's request. Moving the playhead, the loop display and window sizes were built for Logic but never tried there. Logic isn't on the MacBook Air; the user says it's on their Mac mini.

## To check

- With Listen to MMC Input on (Project Settings, Synchronization, MIDI), a click and a drag on the bar numbers move Logic's playhead to within a frame, stopped and playing. Confirm the setting's name and that nothing else is needed.
- Logic reports the playhead's position while stopped, so Tracer can correct its timecode and doesn't show the setup help by mistake.
- The loop (cycle) shows on the right bars.
- The space bar plays and stops Logic while Tracer has the keyboard.
- The window can be dragged to a new size, opens at a sensible size each time, and the Window Size button goes away.

## Acceptance criteria

- Each check passes, or what fails is fixed.
- `docs/features/vocal_pitch_editor.md` says what was confirmed, and in which version of Logic.
