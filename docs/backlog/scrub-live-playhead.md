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

## Acceptance criteria

- Dragging along the ruler moves Live's playhead to the same bar and beat, and letting go leaves it there.
- With the script missing or off, Tracer works as before.
