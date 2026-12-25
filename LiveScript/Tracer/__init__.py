"""Lets the Tracer plugin move Ableton Live's playhead.

A plugin can hear where the host is but can't move it, so Tracer asks this
script over its own virtual MIDI port ("Tracer Playhead"). Install it with
`make live-script`. Written for Live 11 (Python 3.7) and later.

Messages, as SysEx (7D is the ID set aside for private use, 54 is "T"):
- F0 7D 54 01 F7: Tracer asks whether the script is there.
- F0 7D 54 02 F7: the script's answer.
- F0 7D 54 03 b4 b3 b2 b1 b0 F7: move the playhead to b, in 960ths of a
  quarter note from the start of the song, highest 7 bits first.

`TracerExtension/Editor/PlayheadLink.swift` is the other end.
"""

PORT_NAME = "Tracer Playhead"

_PREFIX = (0xF0, 0x7D, 0x54)
_END = 0xF7
_ASK, _ANSWER, _MOVE = 0x01, 0x02, 0x03
_TICKS_PER_BEAT = 960.0


def create_instance(c_instance):
    return TracerPlayhead(c_instance)


class TracerPlayhead(object):
    def __init__(self, c_instance):
        self._live = c_instance

    def receive_midi(self, midi_bytes):
        message = tuple(midi_bytes)
        if len(message) < 5 or message[:3] != _PREFIX or message[-1] != _END:
            return
        command, data = message[3], message[4:-1]
        if command == _ASK and not data:
            self._live.send_midi(_PREFIX + (_ANSWER, _END))
        elif command == _MOVE and len(data) == 5:
            ticks = 0
            for byte in data:
                ticks = (ticks << 7) | byte
            self._move(ticks / _TICKS_PER_BEAT)

    def _move(self, beat):
        song = self._live.song()
        if not song.is_playing and hasattr(song, "start_time"):
            # Where Live starts from the next time it plays.
            song.start_time = beat
        song.current_song_time = beat

    # The rest is what Live calls on every script.

    def suggest_input_port(self):
        return PORT_NAME

    def suggest_output_port(self):
        return PORT_NAME

    def suggest_map_mode(self, cc_no, channel):
        return -1

    def suggest_needs_takeover(self, cc_no, channel):
        return False

    def can_lock_to_devices(self):
        return False

    def is_extension(self):
        return False

    def supports_pad_translation(self):
        return False

    def connect_script_instances(self, instanciated_scripts):
        pass

    def request_rebuild_midi_map(self):
        self._live.request_rebuild_midi_map()

    def build_midi_map(self, midi_map_handle):
        pass

    def port_settings_changed(self):
        pass

    def refresh_state(self):
        pass

    def update_display(self):
        pass

    def disconnect(self):
        pass
