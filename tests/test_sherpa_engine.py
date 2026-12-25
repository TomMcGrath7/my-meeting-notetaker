"""When MeetingKit/engines/sherpa_engine.py listens and when it saves the work.

Invented sound and a stand-in for the model that hears one word per half second of speech: standard library
only, no model. The real one is tried by `sherpa_engine.py --self-test` and EngineSherpaTests.swift.
"""

import importlib.util
import math
import random
import unittest
from pathlib import Path
from types import SimpleNamespace

ENGINE = Path(__file__).resolve().parent.parent / "MeetingKit" / "engines" / "sherpa_engine.py"
spec = importlib.util.spec_from_file_location("sherpa_engine", ENGINE)
engine = importlib.util.module_from_spec(spec)
spec.loader.exec_module(engine)


class Sound(list):
    """As much of a numpy array as the engine uses."""

    def __getitem__(self, i):
        value = list.__getitem__(self, i)
        return Sound(value) if isinstance(i, slice) else value

    def __mul__(self, other):
        return Sound(a * b for a, b in zip(self, other))


numpy = SimpleNamespace(
    sqrt=math.sqrt, mean=lambda v: sum(v) / len(v), float32=float, zeros=lambda n, kind: Sound([0.0] * n),
    concatenate=lambda parts: Sound(x for part in parts for x in part))


class Stream:
    def __init__(self, speech):
        self.speech, self.samples, self.blocks, self.done = speech, 0, [], 0

    def set_option(self, name, value):
        pass

    def accept_waveform(self, rate, sound):
        self.blocks.append((self.samples / rate, max(map(abs, sound)) >= self.speech))
        self.samples += len(sound)

    def input_finished(self):
        pass


class Model:
    """Whatever is at least as loud as `speech` is speech."""

    def __init__(self, speech):
        self.speech = speech

    def create_stream(self):
        return Stream(self.speech)

    def is_ready(self, stream):
        return stream.done < len(stream.blocks)

    def decode_stream(self, stream):
        stream.done += 1

    def is_endpoint(self, stream):
        return stream.done > 8 and not any(is_speech for _, is_speech in stream.blocks[stream.done - 8:stream.done])

    def get_result_all(self, stream):
        times = [at for at, is_speech in stream.blocks[:stream.done] if is_speech][::5]
        return SimpleNamespace(tokens=[" word"] * len(times), timestamps=times)


def listen(levels, speech):
    """Plays a tenth of a second of each level. Gives the number of words, and per block whether it cost work."""
    said, work = [], []
    side = engine.Side(numpy, Model(speech), "them", "en", lambda **message: said.append(message))
    for i, level in enumerate(levels):
        side.take(i / 10, Sound([level, -level] * 800))
        work.append(side.stream is not None)
    side.close()
    return sum(len(m["text"].split()) for m in said if m["type"] == "final"), work


def between(low, high, seconds):
    numbers = random.Random(1)
    return [numbers.uniform(low, high) for _ in range(seconds * 10)]


class QuietAndLoud(unittest.TestCase):
    def test_somebody_who_speaks_evenly_for_a_minute_is_heard_to_the_end(self):
        # As a call evens it out, and the same from somebody far from the microphone.
        for low, high in ((0.04, 0.06), (0.015, 0.02)):
            with self.subTest(low=low):
                words, _ = listen([0.0] * 5 + between(low, high, 60), speech=low)
                self.assertGreaterEqual(words, 118)

    def test_somebody_far_away_is_heard_after_a_pause_in_a_loud_room_too(self):
        far, room = between(0.015, 0.02, 30), [0.012] * 200
        words, _ = listen([0.0] * 5 + far[:200] + room[:35] + far, speech=0.015)
        self.assertGreaterEqual(words, 98)
        words, _ = listen(room + far, speech=0.015)
        self.assertGreaterEqual(words, 58)

    def test_speech_only_a_little_louder_than_a_loud_room_is_heard(self):
        words, _ = listen(between(0.03, 0.04, 30) + between(0.045, 0.06, 30), speech=0.045)
        self.assertGreaterEqual(words, 58)

    def test_a_room_that_hums_costs_no_work_after_a_while(self):
        words, work = listen(between(0.006, 0.007, 60), speech=1)
        self.assertEqual(words, 0)
        self.assertFalse(any(work[250:]))


if __name__ == "__main__":
    unittest.main()
