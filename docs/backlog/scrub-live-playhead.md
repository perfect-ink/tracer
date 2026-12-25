---
priority: p1
components: [TracerExtension/UI, Ableton Live script]
---

# Move Live's playhead from Tracer

## Objective

Dragging along Tracer's bar ruler moves Ableton Live's playhead, and clicking there jumps to that spot.

## Requirements

- A plugin can read the host's position but not set it, so a small Live control-surface script sets `song.current_song_time` when Tracer asks. Live only.
- Find a way for the sandboxed Audio Unit extension to reach the script, and measure how smooth scrubbing is while stopped and while playing.
- Without the script, the ruler stays as it is now: no pointer cursor and no hover change.
- If the space bar doesn't reach Live from Tracer's window, the same script starts and stops it.
- Installing or turning on the script changes Live's settings: ask first.

## Findings (2026-12-25, on a Mac, not yet inside Live)

- A virtual CoreMIDI source works from the extension's sandbox with no new entitlement: all 200 test messages arrived, typically in 0.07 ms, 1.1 ms at worst. Local UDP and TCP need `com.apple.security.network.client`.
- Plan: Tracer sends the target beat as a short SysEx message, about 30 a second while dragging and always the final position; the script's `receive_midi` sets `song.current_song_time` (in beats). Each open Tracer needs its own ID.
- Live 11.3 uses Python 3.7. The script goes in the User Library, `Remote Scripts/Tracer/__init__.py`; the person then restarts Live and chooses Tracer as a Control Surface with "Tracer" as its input.
- Check the space bar in Live before adding it to the script. If Live already handles the key, sending it too would start and stop at once.

## Acceptance criteria

- Dragging along the ruler moves Live's playhead to the same bar and beat, and letting go leaves it there.
- With the script missing or off, Tracer works as before.
