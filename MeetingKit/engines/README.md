# Live speech engines

An engine turns sound into text while a call runs. It is a program of its own, in any language: the app
starts it, writes sound to its standard input and reads text from its standard output. A crash of the
engine cannot touch the recording, and its memory is free again when the call ends.

| File | What it is |
|---|---|
| `sherpa_engine.py` | sherpa-onnx with NVIDIA's streaming Nemotron 3.5 model: English, Dutch, German, Spanish and 24 more languages, on the processor alone |
| `fake_engine.py` | hears nothing and misbehaves on request; for the tests |

## Setting up `sherpa_engine.py`

From the folder of this repo. It downloads 0.5 GB and takes 0.8 GB on the disk.

```bash
E=~/.local/share/meetingkit M=sherpa-onnx-nemotron-3.5-asr-streaming-0.6b-560ms-int8-2026-06-11
python3 -m venv $E/engine
$E/engine/bin/pip install sherpa-onnx numpy
curl -L -o $E/model.tar.bz2 https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/$M.tar.bz2
tar xjf $E/model.tar.bz2 -C $E && rm $E/model.tar.bz2
$E/engine/bin/python MeetingKit/engines/sherpa_engine.py --model $E/$M --self-test
```

The self-test takes about a minute. It runs silence, the hiss of a room and two of the recordings that come
with the model, and ends with code 0 when the engine works.

The engine needs 1 GB of memory while it runs. Its speed is what to look at on a new machine: two people who
speak at the same time cost twice as much as one, and a side that is quiet costs almost nothing. When it cannot keep
up, the transcript gets marked holes and the recording is not touched. `--threads` sets how many processor
cores it uses (2).

`Tests/MeetingKitTests/EngineSherpaTests.swift` measures word errors, delay and memory with your own
recordings; how to start it is written at its top. `tests/test_sherpa_engine.py` in the repo's root checks without a
model when the engine listens and when it saves the work.

## The protocol, version 1

One JSON object per line, UTF-8, both ways. Times are seconds since the start of the recording. `channel`
is `me` (the microphone) or `them` (what the computer plays). Lines and keys that one side does not know
are ignored by it.

**The app writes:**

| Line | Meaning |
|---|---|
| `{"type":"start","version":1,"rate":16000,"language":"nl"}` | Once, after `hello`. Load the model now. No `language`: find out yourself. |
| `{"type":"sound","channel":"me","start":12.3,"samples":"..."}` | Sound: base64 of 16 bit little endian samples, one channel, 16,000 per second. Blocks of one channel come in order. A jump in `start` means that sound is missing there: finish the line before it. |
| `{"type":"finish"}` | No more sound. Finish every open line as `final` and exit with code 0. |

**The engine writes:**

| Line | Meaning |
|---|---|
| `{"type":"hello","version":1,"name":"engine and model","languages":["en","nl"]}` | At once after the start, before the model is loaded. No `languages`: all are welcome. |
| `{"type":"ready"}` | The model is loaded. Sound comes only after this. |
| `{"type":"partial","channel":"me","start":12.3,"text":"Shall we"}` | A guess at the line being spoken now. The whole line so far, not only what is new. |
| `{"type":"final","channel":"me","start":12.3,"end":14.0,"text":"Shall we start?","words":[{"text":"Shall","start":12.3,"end":12.5}],"speaker":"1"}` | The line is done and never changes. `words` and `speaker` (a label for the voice) only when the engine knows them; it must not make them up. |
| `{"type":"heard","channel":"me","end":20.0}` | Everything up to here has been listened to. Say this now and then while nobody speaks: after a crash, sound that was not reported as heard counts as missing. |
| `{"type":"missed","channel":"me","start":30.0,"end":34.0,"reason":"..."}` | This stretch was skipped. It becomes a visible hole in the transcript. |
| `{"type":"error","message":"The model is not there: run ...","fatal":true}` | A sentence the owner of the computer can act on. Before `ready` it ends the attempt. |

What the app does and an engine should count on:

- **Standard output is for the protocol only.** Other text there is ignored. Write logs to standard error;
  its last line is shown when the engine dies.
- **Not reading is how an engine says "slower".** The app never waits: it keeps up to 60 seconds of each side
  while the model loads and up to 90 seconds after that, then drops what it kept and marks it as `missed`. So
  work in one loop that reads, listens and writes, and do not collect sound inside the engine.
- **A side may stop sending.** macOS gives no sound at all while nothing plays. As long as the other side goes on,
  the app then puts up to four seconds of silence behind it, so that the engine can end the line. After that the next
  sound is a jump in `start`. It never goes back: sound that arrives after its silence is marked as `missed` by the app.
- An engine that takes no sound for 20 seconds, or crashes, is started again, at most 3 times per call.
- After `finish` it has 15 seconds; then it and everything it started is ended. An engine that is not `ready` when
  the call ends gets no `finish`: it is ended at once, and what was said is marked as `missed`.
- **When standard input ends without `finish`, exit at once**: the app is gone.
- Text is shown and stored, never run.

To try an engine by hand:

```bash
printf '%s\n' '{"type":"start","version":1,"rate":16000}' '{"type":"finish"}' | python3 fake_engine.py
```
