#!/usr/bin/env python3
"""Live speech to text with sherpa-onnx and NVIDIA's streaming Nemotron 3.5 model.

Speaks the protocol in README.md; setting it up is described there. Both sides of a call share one model,
each with its own stream. Runs on the processor alone, on macOS and Linux.

    sherpa_engine.py --model FOLDER              as the app starts it
    sherpa_engine.py --model FOLDER --self-test  does it work here?
"""

import argparse
import base64
import json
import os
import sys
import time
from collections import deque
from pathlib import Path

RATE = 16000
MODEL = "sherpa-onnx-nemotron-3.5-asr-streaming-0.6b-560ms-int8-2026-06-11"
MODEL_URL = "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/%s.tar.bz2" % MODEL
# The languages NVIDIA calls ready for use, and what the model calls them.
LANGUAGES = {k: k for k in "en nl de es fr it pt tr ru ar hi ko uk pl sv cs no da bg fi hr sk hu ro et".split()}
LANGUAGES.update(ja="ja-JP", vi="vi-VN", zh="zh-CN")

QUIET = 0.0004  # Below this nothing is speech.
LOUDER = 1.8  # Speech is so many times louder than the quietest tenth of a second in the last FLOOR seconds.
FLOOR = 15.0
# No room counts as louder than this. Somebody who speaks evenly for FLOOR seconds is louder, and must not become a floor
# above which somebody far from the microphone (0.015) is not heard. A room of LOUDER times this keeps the model working.
NO_ROOM = 0.008
BEHIND = 1.2  # The model has heard everything but, at most, the newest so many seconds.
BEFORE = 0.5  # Sound kept from before the first loud block. Without a moment before it the model loses the first words.
AFTER = 3.0  # So much quiet after the last words and the stream is closed.
PAUSE = 0.8  # A pause this long ends a line.
LONG, TOO_LONG = 18.0, 28.0  # A line this long ends at the next sentence, or anyway.


class Problem(Exception):
    """A sentence for the owner of the computer."""


def load(folder, threads):
    try:
        import numpy
        import sherpa_onnx
    except ImportError as e:
        raise Problem("The speech engine needs a Python package that is missing (%s). Run: %s -m pip install sherpa-onnx numpy"
                      % (e.name, sys.executable))
    folder = Path(folder).expanduser()
    files = {k: folder / f for k, f in dict(tokens="tokens.txt", encoder="encoder.int8.onnx", decoder="decoder.int8.onnx",
                                            joiner="joiner.int8.onnx").items()}
    missing = [f.name for f in files.values() if not f.is_file()]
    if missing:
        raise Problem("The speech model is not in %s (%s is missing). Download and unpack %s" % (folder, missing[0], MODEL_URL))
    return numpy, sherpa_onnx.OnlineRecognizer.from_transducer(
        num_threads=threads, sample_rate=RATE, feature_dim=128, enable_endpoint_detection=True,
        rule1_min_trailing_silence=1e6, rule2_min_trailing_silence=PAUSE, rule3_min_utterance_length=1e6,
        **{k: str(f) for k, f in files.items()})


def words_of(pieces, times):
    """Pieces of words with one time each, as words with a start and an end. A piece that begins a word begins with a space."""
    words = []
    for piece, t in zip(pieces, times):
        if piece.startswith(" ") or not words:
            words.append({"text": "", "start": t})
        words[-1]["text"] += piece.strip()
        words[-1]["end"] = t + 0.24
    if words:
        words[0]["text"] = words[0]["text"].lstrip(".,;:!?")  # Belongs to the line before, which is gone.
    words = [w for w in words if w["text"]]
    for w, after in zip(words, words[1:]):
        w["end"] = max(w["start"], min(w["end"], after["start"]))
    return words


class Side:
    """One channel of the call."""

    def __init__(self, numpy, model, channel, language, say):
        self.np, self.model, self.channel, self.language, self.say = numpy, model, channel, language, say
        self.stream = None
        self.base = 0.0  # The time in the recording of the first sample of the stream.
        self.cut = 0  # So many pieces of what the stream heard were already said in a line.
        self.end = 0.0  # Everything up to here was given to this object.
        self.loud_until = 0.0
        self.levels = deque([(0.0, QUIET / LOUDER)])  # The time and level of quiet moments.
        self.before = self.nothing = numpy.zeros(int(BEFORE * RATE), numpy.float32)
        self.shown = ""
        self.said_until = 0.0  # The end of the last line or `heard`.

    def take(self, start, sound):
        if not len(sound):
            return
        if abs(start - self.end) > 0.05:
            self.close()  # Sound is missing: what comes now does not belong to the line before.
            self.end = self.said_until = start
            self.before = self.nothing
            self.levels = deque([(start, QUIET / LOUDER)])
        self.end = start + len(sound) / RATE
        if self.loud(sound):
            self.loud_until = self.end
        elif self.stream is None:
            self.before = self.np.concatenate([self.before, sound])[-len(self.nothing):]
            self.heard(self.end)
            return
        if self.stream is None:
            sound = self.np.concatenate([self.before, sound])
            self.base = self.end - len(sound) / RATE
            self.stream, self.cut = self.model.create_stream(), 0
            self.stream.set_option("language", LANGUAGES.get(self.language, self.language or "auto"))
        self.stream.accept_waveform(RATE, sound)
        self.listen()
        if self.end - self.loud_until > AFTER and not self.shown:
            self.close()

    def loud(self, sound):
        """Louder than the room has been at its quietest lately. A side that only hums costs no work this way."""
        tenth = RATE // 10
        levels = [float(self.np.sqrt(self.np.mean(p * p))) for p in (sound[i:i + tenth] for i in range(0, len(sound), tenth))]
        loud = max(levels) >= LOUDER * min(level for _, level in self.levels)
        self.levels.append((self.end, min(max(min(levels), QUIET / LOUDER), NO_ROOM)))
        while self.levels[0][0] < self.end - FLOOR:
            self.levels.popleft()
        return loud

    def listen(self):
        while self.model.is_ready(self.stream):
            self.model.decode_stream(self.stream)
            line = self.line()
            if line["text"] != self.shown:
                self.shown = line["text"]
                self.loud_until = self.end  # Where the model hears new words somebody speaks, however even the sound is.
                self.say(type="partial", channel=self.channel, start=line["start"], text=self.shown)
            length = line["end"] - line["start"]
            if self.model.is_endpoint(self.stream) or (length > LONG and self.shown[-1:] in ".?!"):
                self.end_line()
            elif length > TOO_LONG:
                self.end_line(speaking=True)
        if not self.shown:
            self.heard(self.end - BEHIND)

    def line(self, speaking=False):
        """What was heard since the last line, in the time of the recording. While somebody speaks, the newest word may be half."""
        result = self.model.get_result_all(self.stream)
        self.next_cut = len(result.tokens)
        if speaking:
            self.next_cut = max((i for i in range(self.cut, self.next_cut) if result.tokens[i].startswith(" ")), default=self.next_cut)
        now = slice(self.cut, self.next_cut)
        words = words_of(result.tokens[now], [self.base + t for t in result.timestamps[now]])
        if not words:
            return {"start": self.said_until, "end": self.said_until, "text": "", "words": []}
        # The model names a word shortly after it began.
        start = max(self.said_until, words[0]["start"] - 0.2)
        return {"start": start, "end": max(start, min(self.end, words[-1]["end"])),
                "text": " ".join(w["text"] for w in words), "words": words}

    def end_line(self, speaking=False):
        """The stream itself goes on: a model that starts afresh after each pause loses the words after it."""
        line = self.line(speaking)
        if line["text"]:
            self.say(type="final", channel=self.channel, **line)
            self.said_until = line["end"]
        self.cut, self.shown = self.next_cut, ""

    def heard(self, until):
        if until - self.said_until > 5:
            self.said_until = until
            self.say(type="heard", channel=self.channel, end=until)

    def close(self):
        if self.stream is None:
            return
        # The model looks a little ahead; silence behind the last word brings it out.
        self.stream.accept_waveform(RATE, self.np.zeros(int(1.5 * RATE), self.np.float32))
        self.stream.input_finished()
        self.listen()
        self.end_line()
        self.stream = None
        self.before = self.nothing
        if self.end > self.said_until:
            self.said_until = self.end
            self.say(type="heard", channel=self.channel, end=self.end)


def serve(options, rows, say):
    say(type="hello", version=1, name="sherpa-onnx nemotron-3.5-asr-streaming-0.6b int8 560ms", languages=sorted(LANGUAGES))
    sides, numpy, model, language = {}, None, None, None
    for row in rows:
        m = json.loads(row)
        kind = m.get("type")
        if kind == "start":
            language = m.get("language") or options.language
            numpy, model = load(options.model, options.threads)
            say(type="ready")
        elif kind == "sound" and model:
            channel = m["channel"]
            if channel not in sides:
                sides[channel] = Side(numpy, model, channel, language, say)
            sound = numpy.frombuffer(base64.b64decode(m["samples"]), "<i2").astype(numpy.float32) / 32768
            sides[channel].take(float(m["start"]), sound)
        elif kind == "finish":
            for side in sides.values():
                side.close()
            return


# The recordings that come with the model.
KNOWN = {
    "de": "Alles hat ein Ende, nur die Wurst hat zwei.",
    "es": "No preguntes qué puede hacer tu país por ti, pregunta qué puedes hacer tú por tu país.",
}


def word_errors(right, heard):
    """Words wrong, missing or too many, and how many there should be."""
    def plain(s):
        return "".join(c if c.isalnum() else " " for c in s.lower().replace("'", "")).split()
    a, b = plain(right), plain(heard)
    row = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        last, row[0] = row[0], i
        for j, y in enumerate(b, 1):
            last, row[j] = row[j], min(last + (x != y), row[j] + 1, row[j - 1] + 1)
    return row[-1], len(a)


def self_test(options):
    import wave
    began = time.time()
    numpy, model = load(options.model, options.threads)
    print("model loaded in %.1f s" % (time.time() - began))
    good = True

    def check(what, right):
        nonlocal good
        good = good and right
        print("%-6s %s" % ("ok" if right else "FAILED", what))

    def run(sounds, language):
        said, loads = [], []
        sides = [Side(numpy, model, c, language, lambda **m: said.append(m)) for c in ("me", "them")[:len(sounds)]]
        for i in range(0, max(map(len, sounds)), RATE // 10):
            for side, sound in zip(sides, sounds):
                if i < len(sound):
                    side.take(i / RATE, sound[i:i + RATE // 10])
            loads.append(side.stream is not None)
        for side in sides:
            side.close()
        return [" ".join(m["text"] for m in said if m["type"] == "final" and m["channel"] == s.channel) for s in sides], said, loads

    hiss = numpy.random.default_rng(1).normal(0, 0.003, 30 * RATE).astype(numpy.float32)
    texts, _, loads = run([hiss * 0], "en")
    check("silence gives no words, and no work", texts == [""] and not any(loads))
    texts, _, loads = run([hiss], "en")
    check("the hiss of a room gives no words, and no work after a while", texts == [""] and not loads[-1])
    for language, right in KNOWN.items():
        with wave.open(str(Path(options.model).expanduser() / "test_wavs" / (language + ".wav"))) as w:
            raw = numpy.frombuffer(w.readframes(w.getnframes()), "<i2").astype(numpy.float32) / 32768
            length = len(raw) / w.getframerate()
        # To 16 kHz: good enough for a test, there is nothing above 8 kHz that matters.
        sound = numpy.interp(numpy.arange(int(length * RATE)) / RATE, numpy.arange(len(raw)) * length / len(raw), raw).astype(numpy.float32)
        # The sentence twice with a pause between, on one side in a room that hisses.
        sound = numpy.concatenate([sound, sound[:RATE] * 0, sound, sound[:RATE] * 0])
        length = len(sound) / RATE
        began = time.time()
        texts, said, _ = run([sound, sound + hiss[:len(sound)]], language)
        took = time.time() - began
        for text in texts:
            wrong, words = word_errors(right + " " + right, text)
            check("%s: %d of %d words wrong: %s" % (language, wrong, words, text), wrong * 6 <= words)
        finals = [m for m in said if m["type"] == "final"]
        check("the pause ends a line", len(finals) >= 4)
        check("times are inside the recording", all(0 <= m["start"] <= m["end"] <= length for m in finals))
        print("       %.1f s of sound on two channels took %.1f s" % (length, took))
    return 0 if good else 1


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--model", required=True, help="the unpacked folder of " + MODEL)
    p.add_argument("--language", choices=sorted(LANGUAGES), help="when the app names none; without it the model finds out")
    p.add_argument("--threads", type=int, default=2, help="processor cores to use; more than 2 gains little and takes them from the call")
    p.add_argument("--self-test", action="store_true")
    options = p.parse_args()
    if options.self_test:
        try:
            return self_test(options)
        except Problem as e:
            print("FAILED", e)
            return 1

    # The call itself comes first: a video that stutters is worse than text that comes later.
    try:
        os.nice(5)
    except OSError:
        pass
    # Standard output belongs to the protocol; what a library prints goes to the error output.
    out = os.fdopen(os.dup(1), "w", encoding="utf-8")
    os.dup2(2, 1)

    def say(**message):
        for key in ("start", "end"):
            if key in message:
                message[key] = round(message[key], 3)
        for w in message.get("words", []):
            w["start"], w["end"] = round(w["start"], 3), round(w["end"], 3)
        out.write(json.dumps(message, ensure_ascii=False) + "\n")
        out.flush()

    try:
        serve(options, sys.stdin, say)
    except Problem as e:
        say(type="error", message=str(e), fatal=True)
        return 1
    except BrokenPipeError:
        os._exit(1)  # The app is gone.
    return 0


if __name__ == "__main__":
    sys.exit(main())
