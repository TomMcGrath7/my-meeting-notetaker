# my-meeting-notetaker: instructions for agents

## What this is

A post-meeting note taker for macOS on Apple Silicon. You record a meeting as a voice memo,
and after the call `notetaker.py` processes it in stages: ffmpeg, then the `speech` CLI
(speech-swift) for denoise, diarization, voice activity and word alignment, all on the
device. Only text leaves the machine, for the LLM steps: speaker relabelling, translation to
English and the notes. Those can run on Anthropic, a Claude subscription (`claude-cli`), or a
local Ollama model. Each stage loads one model and releases it, to keep RAM low. An optional
second recording of the same meeting can be merged in (`--second`). A call recorded as two
channels goes in as `--me` (the microphone, so the owner) and `--them` (what the computer
played), and also gives `transcript.jsonl` in MeetingKit's format. DropMemo is a small macOS
app on top of the same pipeline.

## Running and testing

- System tools: `brew install soniqo/tap/speech` and `brew install ffmpeg`.
- Python deps: `uv sync` (only PyYAML). The optional `llm-seam` extra is a private repo:
  `uv sync --extra llm-seam`. Without uv: `python3 -m venv .venv && .venv/bin/pip install -r requirements.txt`.
- Check the `speech` output formats first on a new speech-swift version:
  `python3 notetaker.py check meeting.m4a`
- Full run: `python3 notetaker.py run meeting.m4a --config config.yaml --out-dir ./out`
- Re-run only the LLM steps: `python3 notetaker.py run --from-json out/pipeline.json --config config.yaml`
  (names the speakers from scratch; `--keep-speakers` keeps the saved names)
- The default models: `python3 notetaker.py defaults` (`--json`)
- Alignment report on a past run: `python3 notetaker.py align-report <out-dir>/pipeline.json`
- Wrapper used by DropMemo and the Shortcut: `scripts/process.sh <audio> [notetaker flags]`
- Build the app: `scripts/build_dropmemo.sh` (add `--install` to replace `/Applications/DropMemo.app`)
- Tests: `python3 -m unittest discover -s tests -v`. Stdlib unittest, no audio, model or
  network. Tests that need llm-seam are skipped when it is not installed. To run them all:
  `uv run -q --with-requirements requirements.txt --with-requirements requirements-llm-seam.txt python -m unittest discover -s tests`
- `BRAIN_INTERFACE.md` gives the brain's test command:
  `uv run -q --with-requirements requirements.txt python -m unittest discover -s tests`

## Layout

- `notetaker.py`: the whole pipeline and CLI (`check`, `align-report`, `run`). A script, not a package.
- `tests/test_notetaker.py`: the suite. `tests/fixtures/`: captured real `speech` output the parsers are pinned to.
- `MeetingKit/`: the live side as a Swift package: notices a call, records, live transcript, summary,
  files, command line and MCP server. Its `README.md` has the parts and the file format. The core builds
  and is tested on Linux too: `scripts/swift_test.sh` (set `SWIFT_BIN` when `swift` is not on PATH).
- `DropMemo/DropMemoApp.swift`: the macOS app (built with `swiftc`, no Xcode).
- `scripts/process.sh`: the single entry point for front-ends; what a person picks comes in as env vars.
- `scripts/build_dropmemo.sh`: builds `build/DropMemo.app`.
- `config.example.yaml`: template for participants and meeting context.
- `docs/`: decision logs (transcript cut quality, merging two recordings). Read before
  re-investigating those problems.
- `BRAIN_INTERFACE.md`: how Personal-AI-Brain runs code tasks here.
- `requirements.txt`, `requirements-llm-seam.txt`, `pyproject.toml`, `uv.lock`: dependencies.

## Conventions

- Python 3.10 or newer (llm-seam needs it; the macOS system python3 is 3.9). Stdlib plus PyYAML.
- `llm-seam` is pinned to a release tag in both `pyproject.toml` and
  `requirements-llm-seam.txt`. Keep the two in step. Never commit a local path source.
- Meeting content is private. `config.yaml`, `config.*.yaml`, `out/`, `out-*/`, audio files,
  `pipeline.json`, `config_used.json` and `unfinished.json` are gitignored: never commit them
  or copy their content anywhere.
  Only `config.example.yaml` is tracked.
- Default models are chosen in `notetaker.py` alone (`DEFAULT_MODELS`). `process.sh` and the
  app never name one; a test holds them, and the table in the README, to that.
- Credentials come from the environment (`ANTHROPIC_API_KEY` for the anthropic backend);
  there is no `.env` file.
- Per the README: never run `speech transcribe` on a whole long file; the pipeline chunks it.
- If a new speech-swift version changes its output format, re-capture the fixtures.
- The echo rule (which lines of `--me` are only the others, heard through the loudspeaker)
  stands twice: `echo_verdict` in `notetaker.py`, and
  `MeetingKit/Sources/MeetingKit/Live/EchoFilter.swift`. Change both or none, and the same
  sentences in both tests: `TestEchoRule` and `LiveEchoTests.swift`. One thing is only in
  `notetaker.py`: it looks further around for words whose times are guessed. MeetingKit has
  lines, and their times are real.
- Commit messages and PR descriptions: no em or en dashes, and no Co-Authored-By or other AI attribution lines.
- PR titles, and the squash commit each becomes: `type(scope): what changed, in plain words`.
  Types: feat, fix, docs, refactor, test, perf, chore, ci, build, revert; `!` after the type or
  scope marks a breaking change. Scope is optional, one word for the area (`billing`, `ingest`).
  After the colon, a sentence a reader understands without opening the diff, never "fix: updates"
  or a list of files. A pure version-bump or release PR is `chore(release): X.Y.Z`.
