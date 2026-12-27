# On-device meeting note taker (macOS / Apple Silicon)

Record a meeting as a plain voice memo, then process it **after** the call.
Diarization (who spoke when) and transcription run 100% locally via
[`speech-swift`](https://github.com/soniqo/speech-swift) on the Neural Engine /
MLX. Only **text** leaves the device, and only for the LLM steps (speaker
attribution, notes, translation, and judging a second recording): point those
at a local model and it's fully offline.

Why post-meeting instead of live: real-time tools keep the ASR model, the
diarizer, and a summarizer all resident at once (that's the RAM blowup). Here
each stage loads one model, runs, and releases it before the next starts, so
peak memory ≈ the single largest model, and every stage gets the whole
recording for context instead of trading accuracy for latency.

For notes during a call there is a second, separate part, [MeetingKit](MeetingKit/README.md), with a menu bar app that
builds on a Mac but was never started there yet: [the first try, step by step](MeetingKit/TRY_ON_THE_MAC.md).

## Pipeline

```
audio.m4a
  ├─ ffmpeg            → 16 kHz mono wav
  ├─ speech denoise    → clean.wav            (optional, good for calls)
  ├─ speech diarize    → who spoke when        (turns)
  ├─ speech vad        → where the speech is   (silence is never transcribed)
  ├─ local-models      → word-level timestamps (words), ~60s of speech a call
  │                      (or speech align: the reserve, and for a pasted transcript)
  ├─ bucket            → speaker segments       [local, no model]
  ├─ pipeline.json     → saved here, before the first LLM call
  ├─ LLM relabel       → SPEAKER_00 → "Tom", flag low-confidence  [text only]
  ├─ LLM notes         → summary / decisions / actions            [text only]
  └─ LLM translate     → English transcript, if the memo isn't English [text only]

--me mic.wav --them call.wav   (a call recorded as two channels, no audio.m4a)
  ├─ each transcribed as above; only "them" is diarized
  ├─ echo              → what the microphone heard of the others is left out [local, no model]
  └─ merged by time    → then on as for one recording

--second other.m4a     (the same meeting, recorded on another device)
  ├─ speech vad/align  → its words; no diarization
  ├─ line up on words  → offset + clock drift   [local, no model]
  ├─ shared windows    → the two paired, cut at pauses [local, no model]
  └─ LLM judge         → where the two disagree, on meaning       [text only]
```

The split is deliberate: the **acoustic** layer (`speech`) decides *when* the
speaker changes — an LLM is bad at that from text alone. The **LLM** decides
*who* each anonymous cluster is and fixes obvious misattributions, using the
roster + context you provide. Each does the job it's actually good at.

## Setup

```bash
# 1. speech-swift  (native ARM Homebrew at /opt/homebrew)
brew install soniqo/tap/speech

# 2. ffmpeg for audio normalisation
brew install ffmpeg

# 3. python deps (just PyYAML; everything else is stdlib), managed by uv
brew install uv
uv sync                     # makes .venv from pyproject.toml + uv.lock
#    Optional, see "Do you have access to llm-seam?" below:
# uv sync --extra llm-seam
#    No uv? pip still works: python3 -m venv .venv && .venv/bin/pip install -r requirements.txt

# 4. LLM credentials — cloud (text only leaves device):
export ANTHROPIC_API_KEY=sk-ant-...
#    …or fully local, see "Going fully offline" below.
```

### Do you have access to llm-seam?

Two backends (`ollama` and `claude-cli`) go through
[`llm-seam`](https://github.com/TomMcGrath7/llm-seam), a small shared wrapper
that lives in a **private** repo. It is optional, and the notetaker runs
without it.

**Without access** (the usual case if you were given this repo only): install
`requirements.txt` and nothing else. Everything works except two things.
`--llm-backend claude-cli` is unavailable and says so. `--llm-backend ollama`
falls back to the older OpenAI-compatible call and prints one line telling you
it did: short meetings are unaffected, and a meeting too long for your Ollama
server's context window stops with an error that says what to set on the
server (see [Long meetings](#long-meetings-on-a-local-model-context-window)).
`--llm-backend anthropic` and `--llm-backend openai` never needed it.

**With access:** add the `llm-seam` extra. uv picks a Python 3.10 or newer by
itself (llm-seam requires it; the macOS system `python3` is 3.9 and will not do):

```bash
uv sync --extra llm-seam
```

That pins llm-seam to a release tag (`v0.22.0`; the context-size option the
notetaker needs arrived in `v0.8.0`). With llm-seam checked out beside this repo,
`uv pip install -e ../llm-seam` follows that checkout instead (until the next
`uv sync`). `scripts/process.sh`, which DropMemo and the Shortcut call, installs
the extra itself for the two backends that use it, and rebuilds `.venv` if it is
ever deleted. Without access it says so and goes on. When bumping the tag, change it in `pyproject.toml` and
`requirements-llm-seam.txt` together, then `uv lock`.

## Recording the meeting

The simplest source is the macOS/iOS **Voice Memos** app.

- **In-person / phone on speaker:** record in Voice Memos, then get the file
  onto disk (see below).
- **Video call on the Mac:** the mic won't capture the *other* side. Route
  system audio + mic together with a virtual device (BlackHole or Loopback)
  and record that, or both sides end up as one muffled speaker and diarization
  suffers.

Single-mic mixes work, but distinct voices diarize far better than two people
on tinny phone speakers. `--denoise` helps noisy recordings.

### Getting the file out of Voice Memos

> **Use drag-and-drop — this is the reliable path.** Drag the recording out of
> the Voice Memos app straight onto the DropMemo window (or onto a Finder
> folder). You get a file named after the memo's title, e.g. `Weekly sync.m4a`.

The recordings *do* live on disk at:

```
~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/
```

…but they're stored as `.m4a` files whose names are date/UUID strings, **not**
the titles you gave them — so reaching in there directly is painful and
error-prone. Don't. Drag the memo out instead and let macOS name it for you.

## Usage

```bash
# 0. ALWAYS run this first on a new speech-swift version — it prints the raw
#    `diarize`/`align` output next to what the parsers extracted, so you can
#    confirm the formats match (and tweak parse_diarize/parse_align if not):
python3 notetaker.py check meeting.m4a

# 1. copy the config template and fill in who was there (without a config.yaml
#    the speakers keep their numbers, and everything else works)
cp config.example.yaml config.yaml && $EDITOR config.yaml

# 2. full run
python3 notetaker.py run meeting.m4a --config config.yaml --out-dir ./out

# noisy call, default (pyannote) diarizer, Dutch hint:
python3 notetaker.py run call.m4a --denoise --language nl

# a name went wrong? add context to config.yaml and name the speakers again,
# from the raw voices, without any audio work:
python3 notetaker.py run --from-json out/pipeline.json --config config.yaml

# keep the names, and make only the notes and the translation again:
python3 notetaker.py run --from-json out/pipeline.json --keep-speakers
```

Prefer not to touch the command line? See **Front-ends** below — the DropMemo
app and a Shortcut both wrap this so you only ever drag in a file.

### When something fails

The audio work takes the longest, so a failure after it does not cost it:

- **Before it starts**, the run checks the config, the files and the LLM: a
  missing API key, a server that is off or a model that Ollama or the Anthropic
  API does not have stops the run right there. Any other server only gets a
  warning when it does not list the model, since some answer to every name.
  (The check sends no text and costs nothing.)
- **As soon as it is done**, the words and speakers are saved in
  `pipeline.json`, before any model is asked for anything.
- **A step that fails stops no other step.** Without the translation you still
  get the notes; without any LLM you still get the transcript, under
  `SPEAKER_00`, `SPEAKER_01`. Translation batches that were done are kept, and
  the rest is marked `[untranslated]`.
- **At the end** the run says what failed and why, prints the exact command that
  makes only what is missing, and exits non-zero. Batches of the translation or
  of the judging that were done are not asked for again. The command uses the
  participants and context of this run, from `config_used.json` in the out
  folder, so it still works after DropMemo wrote `config.yaml` for the next memo.
  (In DropMemo the command is in the log. **Run again** there starts over from
  the recording.)

An LLM answer that was cut off, refused or empty counts as a failure, and so does
one that holds no notes, no translated line or no verdict at all; it is
never saved as if it were finished. A paid API that is overloaded or rate-limited
is asked again after 2, 8 and 30 seconds (or after the wait it names). A paid
request that got no answer in time is not sent again, since the first one may
still be billed.

### Long meetings (chunking)

`speech align` — whether it transcribes or force-aligns — only handles a few
minutes of audio per call; on a long recording it silently squashes every word
timestamp into the first ~2 minutes, which then scrambles speaker attribution.
notetaker works around this automatically: it slices the audio into
`--align-chunk` windows, aligns each, and stitches the timestamps back together.
You don't have to do anything; just know an hour-long file means several passes.

**Transcribing (the default) only sends the speech.** `speech vad` finds where
people are talking (on a loudness-normalised copy, so a quiet phone call is
still heard), and the speech is spliced into chunks of about 60 seconds
(`--vad-chunk`) with short pauses between, then every word is mapped back to
its real time in the recording. Silence never reaches the ASR, because long
silence is what breaks it: on an 80-minute, one-sided Spanish call, 5-minute
chunks that were mostly silence came back as hundreds of "Sisa. SISA. Sasi…"
and an invented dialogue about a market crash, while the same audio in short
chunks came back as what was said. A filter then replaces any decoder loop
that still gets through with `[…]`. Talk that goes on for longer than a chunk is
cut in a pause between two words; only talk without any pause is cut at the full
length.

**Never run `speech transcribe` on a whole long file** (checked 2026-11-13 on a 14-minute,
noisy, multi-person room recording). Whisper looped on one phrase and kept about 1160 of
roughly 1700 words; Qwen3-ASR 1.7B stopped after 441. Cut into 25-second chunks, Qwen3
1.7B gave the fullest text (and got file types like `.kml` and "DWG" right where Whisper
garbled them); Whisper chunked was close behind and read better on some phrases. Far-field
room audio is still rough on either (names and numbers are misheard). `notetaker.py run
--model 1.7B` gave the same opening as 0.6B, so that flag's effect on the ASR step is
unproven.

`--no-vad` goes back to fixed windows over the whole file. Those windows, and
the ones a provided transcript uses, differ by mode:

- **transcribing** with `--no-vad`: **300s**.
- **force-aligning** (`--transcript`): **120s** — the forced aligner overloads on
  longer chunks (feeding it ~700 words / 300s makes it dump the whole chunk into
  the first ~140s), so it needs a tighter window.

Pass `--align-chunk N` to override.

**What came back is checked**, in whichever way the words were made. A `⚠️` line on
stderr names the chunk and its time in the recording when

- its words all sit in the front of the window (`collapsed`): their times, and so
  their speakers, cannot be trusted;
- the aligner gave no time for some words of the text (it stops, or passes over a few,
  without saying so). They are kept where they were said, with a guessed time;
- ten seconds or more sounded like speech and not one word came out.

`--strict` makes each of these a hard failure (non-zero exit). Words that the aligner
gave twice are kept once, and a line says how many.

A provided transcript is untimed, so it is first split across chunks by time.
Where a chunk got more text than its audio holds, the aligner crushes the
excess into a tail of zero-length words; a second pass moves that tail into the
next chunk's text and re-aligns just those two chunks, at most twice
(`--realign-passes N`, `0` turns it off; chunks already covering 90% of their
window are left alone). `--align-report` prints, per chunk, the word count, the
share of words under 0.05s and the window coverage, before and after that pass.
For a run you already have, `align-report` reads its `pipeline.json` (give the
chunk size it was aligned with):

```bash
python3 notetaker.py align-report out-20260702-001651/pipeline.json --align-chunk 300
```

> Debugging bad speaker cuts or timestamps? Read
> [`docs/transcript-cut-quality.md`](docs/transcript-cut-quality.md) first — it
> records the root cause and, importantly, the plausible-but-wrong fixes we
> already ruled out, so they don't get retried.

### A call recorded as two channels

MeetingKit records a call as two files that start together: your microphone, and
what the Mac plays. Give both, and nobody has to guess which voice is yours:

```bash
python3 notetaker.py run --me audio/me.wav --them audio/them.wav \
    --owner "Your Name" --meeting "path/to/the meeting's folder"
```

- **Everything in `--me` is you** (`--owner`, or "Me"), without a search for
  speakers. Only `--them` is split by voice and named. If more people sit at your
  microphone, their words stand under your name too.
- **The two are merged by time**, sentence by sentence, so two people who talk at
  once do not cut each other to pieces.
- **Loudspeakers:** the microphone then hears the others too. A line that only
  repeats what they said at that very moment is left out; the run says how many words
  that were, and `pipeline.json` keeps them under `echoes`. The rule is the one of
  MeetingKit's `EchoFilter`: one word in the middle may be misheard, not the first or
  the last. A line that may also be yours stays, marked `⚠️ uncertain`. With a headset
  there is nothing to leave out.
- **`transcript.jsonl`** is the result in MeetingKit's line format, for the app to take
  over. Speech that the recogniser made nothing of (ten seconds or more in one chunk) is
  there too, each stretch as a line with `missing`: a hole is not silence.
- **`--meeting`** takes the participants and the context (title, app, start) from the
  meeting's `meeting.json`. A `--config` you name beside it adds its context, and its
  participants count instead (`participants: []` names nobody). `./config.yaml` is then
  not read by itself.
- **A meeting's folder is only read.** An `--out-dir` in one is refused, for every kind
  of run: `notes.md` in there is what you typed.
- A side on which nobody speaks costs a warning, not the run.

`--second`, `--transcript` and `--align-report` do not go together with it. To name the
speakers again, or to correct your own name, run `--from-json out/pipeline.json` as
usual (with `--owner "Your Name"`).

### Two recordings of the same meeting

Recorded the meeting on two devices (two phones, a phone and a laptop)? Give
the second one with `--second`:

```bash
python3 notetaker.py run phone-a.m4a --second phone-b.m4a --config config.yaml

# both already processed on their own: no audio work at all, and the names stay
python3 notetaker.py run --from-json out-a/pipeline.json --keep-speakers \
    --second out-b/pipeline.json
```

- **The louder recording is the default** (`--primary louder`, measured with
  ffmpeg): it gets the diarization, the speaker names, `transcript_named.md`
  and the notes, exactly as a run without `--second` would. `--primary first`
  or `second` overrides. With `--transcript`, or when either side is a
  `pipeline.json`, the first is the default.
- **The other recording is only transcribed**, then lined up with the first
  **on the words, not the audio**: runs of 5 matching words (case, accents and
  punctuation ignored) give the offset between the two clocks, and across 10
  minutes or more the clock drift. The recordings need not start together. If
  too few runs agree, the two are not the same conversation: the run says so,
  merges nothing, and still finishes with the first recording's outputs.
- **One shared timeline** is cut at pauses (over 1.2s once a window is 8s long,
  and at 35s regardless) and the two are paired window by window.
- **An LLM judges each window on meaning** (same / differ / unclear), 45
  windows a call, because word overlap is a poor test: it is low even where
  both recordings say the same thing. `--no-judge` skips the call and ranks by
  word overlap alone.

It writes three more files: `transcript_merged.md` (the default recording's
text, under the speaker of each sentence, the other filling the stretches it
has nothing for, and a small "B heard:" line only where the judge said the two differ), `disagreements.md`
(the differing windows ranked worst first, each phrase by phrase, with the
time in both recordings) and `merge.json`. A stretch only the other recording
heard while the default one was running is marked unconfirmed: a quiet
recording invents fluent text where it cannot hear.

Not built: the notes and `transcript_en.md` still come from the default
recording alone, the audio is not volume-normalised before ASR, and there is no
second-opinion transcription of the disputed passages.
[`docs/two-recordings.md`](docs/two-recordings.md) is the method this follows,
worked by hand, and has the traps (`--context` leaking into the transcript, ASR
on un-normalised quiet audio).

If you already have a transcript (e.g. exported from Voice Memos), hand it over
and notetaker **force-aligns** it instead of transcribing — better text, and it
skips ASR entirely:

```bash
python3 notetaker.py run meeting.m4a --transcript voice-memo.txt
```

### Outputs (`./out/`)

One run at a time writes in a folder; a second one stops at once and says so.

| file | what |
|---|---|
| `transcript_named.md` | speaker-attributed transcript; `⚠️ uncertain` marks flagged turns |
| `transcript.jsonl` | with `--me` and `--them`: the same transcript, one JSON object per spoken line, as MeetingKit writes it |
| `transcript_en.md` | the same transcript in English, when the memo is in another language (`--no-translate` to skip; nothing is written for an English memo or `--language en`). Lines that are plainly English are not sent to the model |
| `notes.md` | summary, key decisions, action items, open questions |
| `pipeline.json` | every intermediate — re-run the LLM steps without re-processing audio |
| `transcript_merged.md` | with `--second`: both recordings as one transcript, times on the default recording's clock |
| `disagreements.md` | with `--second`: where the two recordings disagree, ranked, phrase by phrase |
| `previous-<time>/` | what an earlier run left in this folder, moved aside so that two meetings never mix |
| `config_used.json` | the participants and context this run used |
| `unfinished.json` | only after a failure: the batches that were done, for the run that goes on. Delete it to have them made again |
| `merge.json`, `second.json` | with `--second`: the offset, drift and every window; and the second recording's words (reuse as `--second out/second.json`) |

## Tests

```bash
python3 -m unittest discover -s tests -v
```

The tests that drive llm-seam's Ollama client are skipped when llm-seam is not
installed, and the fallback tests run either way. To run all of them without
touching your venv:

```bash
uv run -q --with-requirements requirements.txt \
    --with-requirements requirements-llm-seam.txt \
    python -m unittest discover -s tests
```

Stdlib `unittest` only (no extra deps), no audio/model/network — runs in
seconds. Covers `run` from the first saved file to the last printed line with
the audio tools faked, and the pure functions that actually break things: the
`diarize`/`align` output parsers (pinned against captured real `speech` output
in `tests/fixtures/`, so a format drift fails loudly instead of silently
corrupting output), word→speaker attribution (`merge`), the alignment
chunking + collapse guard, the two-recordings merge (`--second`), and the echo rule for
two channels, held to the sentences of MeetingKit's own tests (`LiveEchoTests.swift`:
change both or none). If you upgrade speech-swift and `notetaker.py check`
shows a new output format, re-capture the fixtures.

## Default models

`notetaker.py` alone chooses the model when you do not. DropMemo and
`process.sh` send a model only when you picked one. `python3 notetaker.py
defaults` prints this list (`--json` for a program):

| `--llm-backend` | default model | |
|---|---|---|
| `anthropic` | `claude-sonnet-5-6` | the paid API |
| `claude-cli` | `sonnet` | the newest Sonnet, on your subscription |
| `ollama` | `qwen3:8b` | on this machine, about 5 GB of RAM |
| `openai` | `qwen3:8b` | when an Ollama is behind it; for any other server name the model yourself |

Speech recognition (`--model`) defaults to `main`: the voice model that
`~/.config/local-models.toml` names for this Mac, through the `local-models` command
(Personal-AI-Brain, `tools/local-models`). Since 2026-12-27 that is Cohere Transcribe 2 Nano. A saved
14-minute call took this pipeline 15 s and came to 2,064 words, against Qwen's 2,098, with about
1 GB of memory against 6 to 7 GB. Qwen `1.7B` takes over when that command is missing, fails, hears no words or does not know the
language, and always times a pasted transcript. Set `--language` for a call in a language outside
its 14 (ar de el en es fr it ja ko nl pl pt vi zh): it cannot tell by itself that it does not know one.

To pick another: `--model-llm <name>`, the model field in DropMemo, or
`CLAUDE_MODEL` / `OLLAMA_MODEL` for `process.sh`.

## Going fully offline

The LLM steps can run on a local model. For Ollama (get the model once with
`ollama pull <name>`):

```bash
python3 notetaker.py run meeting.m4a --llm-backend ollama
```

`--base-url` defaults to `http://localhost:11434` and may be written with or
without a trailing `/v1`. For any other OpenAI-compatible server (LM Studio,
your LiteLLM router, speech-swift's own `speech-server`) use
`--llm-backend openai --base-url http://localhost:1234`. That is also the older
way to reach Ollama; it still works but is deprecated there, because it cannot
size the context window (see
[Long meetings](#long-meetings-on-a-local-model-context-window)).

A frontier model is meaningfully better at the messy attribution step; a strong
local model is fine for notes. To mix them, name the speakers on one backend
with `--no-notes --no-translate`, then run `--from-json out/pipeline.json
--keep-speakers` on the other.

> **Size the local model against your free RAM, not your total RAM.** Ollama
> holds the whole model resident for the length of the run. An 18 GB model on a
> 24 GB machine with an IDE and a VM already up pushed the system into swap
> thrash hard enough that WindowServer missed its watchdog and the session died.
> The default (~5 GB) is the safe local choice.
> `scripts/memory-guard.sh` in Personal-AI-Brain sheds apps before that point.

### Frontier quality on your Claude subscription (no API key)

`--llm-backend claude-cli` routes the text steps through the local `claude`
binary, so they run on your **Claude Pro/Max subscription** instead of the
pay-per-token API — no `ANTHROPIC_API_KEY`, no per-call cost (subscription rate
limits apply). In DropMemo this is the **Claude (sub)** backend. It needs
llm-seam. Each call asks for a bare session: no tools, no MCP servers, none of
your own Claude Code settings, and no session file on this machine. As with the
API, the text itself goes to Anthropic.

**This is the default** for `scripts/process.sh` and DropMemo (since
2026-08-27). It is the best of the three on every axis that matters here: it is
the frontier quality the attribution step wants, it costs nothing on a Max plan,
and the work happens off-box, so it adds no memory pressure to a machine that is
already running local diarization and alignment. Override with `LLM_BACKEND=openai`
(plus `OLLAMA_MODEL`) to go fully offline.

```bash
python3 notetaker.py run meeting.m4a --llm-backend claude-cli
```

> Note: the LLM backend only affects the *text* steps. It has **no** effect on the
> speed of diarization or alignment: those are local `speech` audio passes. To speed *those* up, use a smaller ASR model
> (`--model 0.6B`); to speed up the text steps, use a smaller local model.

> **Don't** point this at Apple's on-device Foundation Model: its hard
> 4096-token context can't hold a full meeting transcript without chunking.
> Target Ollama with a 14B+ model instead.

### Long meetings on a local model (context window)

A local server loads a model with a fixed context window, and Ollama's default
is small (a few thousand tokens). An hour of talk is around 15,000. A prompt
longer than the window is **cut to fit, with no error**, so the notes used to
come back covering only part of the meeting.

**`--llm-backend ollama` asks for a window that fits.** It talks to Ollama's
native `/api/chat` (through llm-seam), which takes a context size per request.
For each LLM step the notetaker:

1. estimates the prompt at 3 characters a token (deliberately high: speech is
   4 or more), adds the reply budget, and rounds up to the next 2,048;
2. asks Ollama for exactly that window, so a ten-minute memo gets a small one
   and an hour gets about 24,000;
3. **refuses to run** if that is more than the cap, and says how long the
   prompt is, what window it needs and what the cap is. It never cuts;
4. checks the answer: Ollama reports how many prompt tokens the model actually
   read, and if that is far fewer than were sent, or it filled the whole
   window, the run stops.

The cap is `num_ctx_max`, 32,768 tokens by default, which is about 95 minutes
of talk. A context window is RAM on top of the model itself: at 32,768 it is
roughly 5 GB extra for an 8B or 14B model (an estimate from the models'
shapes, not a measurement), which a 24 GB Mac can hold; 65,536 would double
that. Set it lower on a smaller machine or higher on a
bigger one, in any of three places (first one wins):

```bash
python3 notetaker.py run meeting.m4a --llm-backend ollama --num-ctx-max 65536
NOTETAKER_NUM_CTX_MAX=65536 scripts/process.sh meeting.m4a
```

```yaml
# config.yaml (DropMemo rewrites this file on every run, so from DropMemo use
# the environment variable)
num_ctx_max: 65536
```

Two things to know. Ollama reloads the model when the window size changes, so
the first LLM step of a long meeting takes a little longer to start. And a
meeting too long for any window you can afford still needs `--llm-backend
claude-cli`; splitting a transcript into chunks and merging the notes is not
built yet.

**Without llm-seam, or with `--llm-backend openai`,** the request goes to the
OpenAI-compatible `/v1/chat/completions`, which has no field for a context
size. That path cannot ask, so it only checks: if the server read far fewer
prompt tokens than the prompt holds, the run stops and says how long the prompt
was, how much of it was read, and what context size would fit it. Fix it on the
server:

```bash
OLLAMA_CONTEXT_LENGTH=32768 ollama serve        # or, per model, a Modelfile:
#   FROM <your model>
#   PARAMETER num_ctx 32768
```

On every path, `NOTETAKER_ALLOW_TRUNCATED=1` turns the stop into a warning, and
a server that reports no prompt token count cannot be checked and is let
through. `--llm-backend claude-cli` has no such limit.

## Tuning

- **Diarizer:** `--diarize-engine pyannote` (default, segmentation + speaker
  embeddings; add `--vad-filter`) vs `sortformer` (end-to-end CoreML on the
  ANE, faster — but its CoreML model fails on some macOS/Silicon setups and
  silently returns zero speakers, so confirm with `check` before relying on
  it). If one over-splits a speaker, try the other — the LLM merges duplicates.
- **Over-splitting:** the diarizer often splits one voice into several
  `SPEAKER_xx` clusters (a 3-person call came out as 8). The LLM relabel merges
  them back to your roster, and a small stray it misses (under 30 seconds and 5%
  of the words) is reassigned to the nearest named speaker and flagged `⚠️`. To cut it at the source, lower
  `--cluster-threshold` (speech default 0.715; lower = fewer speakers) toward
  your known head count.
- **Speech model:** `--model main` (default) is this Mac's own choice; `1.7B` and `0.6B` are Qwen,
  the larger one more accurate.
- **Bad attribution?** The single biggest lever is the `context:` block — add
  roles and who-asks-vs-answers. The model is told to *flag* rather than guess
  when unsure, so trust the `⚠️` marks and skim those in the audio. The roster
  in `participants:` is enforced: the LLM can only assign those names. After a
  change, run `--from-json` again: it starts from the raw voices.
- **"Unknown speaker 1"** is a voice that matches nobody in `participants:`. What
  they said is never put under a listed name. The run says how long they spoke;
  add the name and run `--from-json` again.
- **Local model choice:** any 14B+ instruction-follower works for attribution +
  notes. A general *instruct* model tends to
  follow the strict label format better than a coding model.
- **Schema drift:** if a future `speech` release changes the JSON/line format,
  `check` will show it and you adjust `parse_diarize` / `parse_align` — the two
  functions are isolated and commented for exactly this.

## Front-ends

So you never deal with paths, three layers all call the **same**
`scripts/process.sh` (Claude-subscription defaults + a timestamped out-dir):

**`scripts/process.sh`**: pass an audio file (or `--me` and `--them`) plus any extra
`notetaker.py` flags:

```bash
scripts/process.sh ~/"Desktop/Weekly sync.m4a"            # uses your defaults
scripts/process.sh call.m4a --denoise --cluster-threshold 0.55
```

The last line it prints is `OUT_DIR=<folder>`, also when a later step failed and
only the transcript is there. The Mac stays awake until it is done, unless you
close the lid.

Override via env: `LLM_BACKEND` (default `claude-cli`), `CLAUDE_MODEL`,
`OLLAMA_MODEL` (see [Default models](#default-models)), `OLLAMA_URL`, `OUT_ROOT`.
`LLM_BACKEND=openai` has always meant local Ollama here, and the script now
runs it as `--llm-backend ollama` (`LLM_BACKEND=ollama` is the same thing).
Append `--llm-backend openai` to force the older call.

**DropMemo** (macOS app) — one window, one tab per memo: drag a memo onto it (or use the file
picker), set **who's in the meeting** (the participants + context fields are written
to `config.yaml` when that memo starts, and the first tab is pre-filled from it on launch), pick the
backend / LLM model / denoise / diarize-engine / **ASR size** / **language**,
optionally **attach a transcript** (a Voice Memos export, force-aligned to
the audio; only one in the memo's own language, since Voice Memos may give an
English transcript of a Dutch or Spanish memo, and aligning that to the audio
puts English words on the wrong speech. Leave it empty and the memo is
transcribed, with `transcript_en.md` written for you), optionally drop a
**second recording of the same meeting** on the slot under the drop zone (see
[Two recordings of the same meeting](#two-recordings-of-the-same-meeting)),
watch the pipeline stream live, and
**Stop** (⌘.) any time. On completion it reveals the out-dir and opens
`notes.md`. Build it without Xcode:

```bash
scripts/build_dropmemo.sh          # → build/DropMemo.app (swiftc, ad-hoc signed)
open build/DropMemo.app
scripts/build_dropmemo.sh --install   # also replace /Applications/DropMemo.app
```

It registers as a handler for `.m4a/.wav/.mp3`, so **Open With ▸ DropMemo** and
dropping a memo on its Dock icon both work. A file opened that way fills the
current tab if it has no recording yet, and gets a tab of its own otherwise.

**Several memos: tabs and a queue.** Each memo has its own tab, holding its own
recording, participants, context and controls; **+** (⌘T, or File ▸ New Memo Tab) opens another and
copies the controls (backend, model, denoise, diarizer, ASR size, language),
but not the recording or roster. **Process** (⌘Return) on an idle app starts at
once; while something runs or waits, the button reads **Add to queue**. Queued memos run one at a time, top to bottom, so only
one pipeline (one ASR model, one local LLM) is ever in RAM. Each memo's roster
is written to `config.yaml` right before that memo starts, so a queued memo can
still be edited: click its row on the **Jobs** tab to open it. Jobs also lists
every memo's status, opens a finished one's notes, and runs a failed one again.
**Stop** ends only the running memo and pauses the queue until **Resume queue**
(on the Jobs tab, or on a queued memo's tab); processing a memo when nothing
else is queued starts it anyway. The context mic is off while a memo
processes, and a queued memo waits for a voice note to finish transcribing:
each loads its own speech model.
The queue lives in memory: quitting with work left asks first, then forgets it.

The **context** box has a mic button: click it, say what the call is about, click
again to stop. The note is transcribed on this Mac with the same speech model the
pipeline uses and appended to whatever is already in the box; nothing leaves the
machine. First click prompts for Microphone access. Because the app is ad-hoc
signed, macOS may re-prompt after a rebuild.

**Shortcut (no Xcode needed)** — make a Shortcut that **Receives audio**, then
**Run Shell Script** with:

```bash
/path/to/my-meeting-notetaker/scripts/process.sh "$1"
```

Because it accepts audio, it appears in the Voice Memos **Share** sheet — share
a memo straight to it. (Drag-and-drop out of Voice Memos onto DropMemo is still
the most reliable route, since it yields a properly titled file.)
