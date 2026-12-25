---
priority: p1
components: [TracerExtension/UI, Ableton Live script]
status: incomplete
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
- The space bar already reaches Live from Tracer's window, so the script doesn't handle it.

## Acceptance criteria

- Dragging along the ruler moves Live's playhead to the same bar and beat, and letting go leaves it there.
- With the script missing or off, Tracer works as before.

## Unverified

The code is written (`LiveLink.swift`, `LiveScript/Tracer/__init__.py`). Still to check:

- It builds on a Mac, and the virtual MIDI input that hears the script's answer works from the extension's sandbox. Only the output has been tried.
- In Live, after `make live-script` and turning the script on (ask first): the ruler reacts, the playhead lands on the right beat while stopped and playing, the space bar then starts from there, and dragging is smooth.
- Live finds the port again when Tracer loads after Live has started, and when the set is reopened.
- With two Tracers in a set, both rulers work. If Live runs each in its own process, there are two ports with one name and only one is connected.
