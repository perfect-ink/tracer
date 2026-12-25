"""Tests for the Ableton Live script, with a stand-in for Live."""

import importlib.util
import pathlib
import sys
import unittest

sys.dont_write_bytecode = True

SCRIPT = pathlib.Path(__file__).parent.parent / "LiveScript" / "Tracer" / "__init__.py"
spec = importlib.util.spec_from_file_location("tracer_live_script", SCRIPT)
script = importlib.util.module_from_spec(spec)
spec.loader.exec_module(script)


class Song:
    def __init__(self, is_playing=False):
        self.is_playing = is_playing
        self.current_song_time = 0.0
        self.start_time = 0.0


class Live:
    def __init__(self, song):
        self._song = song
        self.sent = []

    def song(self):
        return self._song

    def send_midi(self, message):
        self.sent.append(message)


class TracerPlayheadTests(unittest.TestCase):
    def setUp(self):
        self.song = Song()
        self.live = Live(self.song)
        self.playhead = script.create_instance(self.live)

    def test_answers_when_asked(self):
        self.playhead.receive_midi((0xF0, 0x7D, 0x54, 0x01, 0xF7))
        self.assertEqual(self.live.sent, [(0xF0, 0x7D, 0x54, 0x02, 0xF7)])

    def test_moves_the_playhead(self):
        # 80.5 beats is 77,280 ticks: 4 * 128 * 128 + 91 * 128 + 96.
        self.playhead.receive_midi((0xF0, 0x7D, 0x54, 0x03, 0, 0, 4, 91, 96, 0xF7))
        self.assertEqual(self.song.current_song_time, 80.5)
        self.assertEqual(self.song.start_time, 80.5)

    def test_leaves_the_start_alone_while_playing(self):
        self.song.is_playing = True
        self.playhead.receive_midi((0xF0, 0x7D, 0x54, 0x03, 0, 0, 0, 7, 64, 0xF7))
        self.assertEqual(self.song.current_song_time, 1.0)
        self.assertEqual(self.song.start_time, 0.0)

    def test_ignores_anything_else(self):
        for message in [(), (0x90, 60, 100), (0xF0, 0x7D, 0x54, 0xF7), (0xF0, 0x7D, 0x54, 0x03, 1, 0xF7),
                        (0xF0, 0x7E, 0x54, 0x03, 0, 0, 0, 7, 64, 0xF7), (0xF0, 0x7D, 0x54, 0x03, 0, 0, 0, 7, 64)]:
            self.playhead.receive_midi(message)
        self.assertEqual(self.song.current_song_time, 0.0)
        self.assertEqual(self.live.sent, [])


if __name__ == "__main__":
    unittest.main()
