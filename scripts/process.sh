#!/usr/bin/env bash
#
# process.sh — the one entry point for turning a recording into notes.
#
# Both the DropMemo macOS app and the Voice Memos Shortcut call this. It wraps
# `uv run` + notetaker.py with Tom's defaults (Claude subscription backend, a
# fresh timestamped out-dir) so callers only ever pass an audio path. Any extra flags are forwarded verbatim to
# notetaker.py, so `--denoise`, `--language nl`, `--diarize-engine sortformer`,
# `--llm-backend anthropic`, etc. all still work through here.
#
# Usage:
#   scripts/process.sh /path/to/recording.m4a [extra notetaker flags...]
#   scripts/process.sh --me mic.wav --them call.wav [extra notetaker flags...]
#
# Override defaults via env (handy from the app's controls strip / a Shortcut):
#   LLM_BACKEND    openai | ollama | claude-cli | anthropic  (default: claude-cli;
#                  openai and ollama both mean local Ollama here. claude-cli
#                  routes via the `claude` binary / your subscription: $0 on a
#                  Pro/Max plan and, unlike Ollama, it costs this Mac no RAM)
#   CLAUDE_MODEL   model for claude-cli
#   OLLAMA_MODEL   local model name
#   OLLAMA_URL     OpenAI-compatible URL   (default: http://localhost:11434)
#   OUT_ROOT       where out-dirs are made (default: the repo root)
#
# Without a model, notetaker.py takes its own default for the backend
# (`notetaker.py defaults` lists them). No default is written down here.
#
# On OLLAMA_MODEL: keep it small enough to fit beside whatever else is open.
# An 18 GB model was the default until 2026-08-27, when it wedged a 24 GB Mac
# hard enough to take WindowServer down with it.
#
# The LAST line printed is machine-readable for the caller, also when a step
# failed and there is a transcript all the same (the exit code says which):
#   OUT_DIR=/abs/path/to/out-YYYYmmdd-HHMMSS
# DropMemo parses that to reveal the folder in Finder and open notes.md.

set -euo pipefail

# An app launched from Finder/Dock (DropMemo) or a Shortcut inherits the bare GUI
# PATH (/usr/bin:/bin:/usr/sbin:/sbin), not the shell's, so Homebrew's `speech`
# and `ffmpeg` and ~/.local/bin's `claude` are invisible and notetaker dies on
# "required binary 'speech' not found on PATH". Put the usual install dirs first.
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"

# --- locate the repo (this script lives in <repo>/scripts) -------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"

# uv owns the environment (pyproject.toml + uv.lock): `uv run` builds or repairs
# .venv on demand, so a deleted venv no longer stops a recording. Until
# 2026-11-25 this was a hand-made pip venv, and when .venv vanished every run
# died on "venv python not found".
UV="$(command -v uv || true)"
NOTETAKER="$REPO/notetaker.py"

# --- args --------------------------------------------------------------------
if [[ $# -lt 1 ]]; then
  echo "usage: $(basename "$0") <audio-file> [extra notetaker flags...]" >&2
  echo "       $(basename "$0") --me <file> --them <file> [extra notetaker flags...]" >&2
  exit 2
fi
# The two channels of a call come as flags, and then there is no file in front.
AUDIO=""
if [[ "$1" != --* || -f "$1" ]]; then AUDIO="$1"; shift; fi
# A name that begins with "-" would be read as a flag further on.
if [[ "$AUDIO" == -* ]]; then AUDIO="./$AUDIO"; fi

if [[ -n "$AUDIO" && ! -f "$AUDIO" ]]; then
  echo "error: audio file not found: $AUDIO" >&2
  exit 1
fi
if [[ -z "$UV" ]]; then
  echo "error: uv not found on PATH" >&2
  echo "       run:  brew install uv" >&2
  exit 1
fi

# --- defaults (overridable via env) ------------------------------------------
LLM_BACKEND="${LLM_BACKEND:-claude-cli}"
OLLAMA_URL="${OLLAMA_URL:-http://localhost:11434}"
OUT_ROOT="${OUT_ROOT:-$REPO}"

STAMP="$(date +%Y%m%d-%H%M%S)"
OUT_DIR="$OUT_ROOT/out-$STAMP"

# LLM_BACKEND=openai has always meant "local Ollama" in this script (it is what
# OLLAMA_URL / OLLAMA_MODEL configure, and what DropMemo sends). notetaker's
# name for that is now `ollama`: Ollama's native API, which can size the
# context window to the meeting, where the OpenAI-compatible one silently cut a
# long transcript. `ollama` is accepted here too. To force the old path, or to
# reach a different OpenAI-compatible server, append `--llm-backend openai`.
[[ "$LLM_BACKEND" == "ollama" ]] && LLM_BACKEND="openai"
NOTETAKER_BACKEND="$LLM_BACKEND"
[[ "$LLM_BACKEND" == "openai" ]] && NOTETAKER_BACKEND="ollama"

# --- assemble the notetaker invocation ---------------------------------------
ARGS=(run)
[[ -n "$AUDIO" ]] && ARGS+=("$AUDIO")
ARGS+=(--out-dir "$OUT_DIR" --llm-backend "$NOTETAKER_BACKEND")

# A model is passed on only when somebody picked one. For --llm-backend
# anthropic it comes from the user's extra flags.
MODEL=""
if [[ "$LLM_BACKEND" == "openai" ]]; then
  ARGS+=(--base-url "$OLLAMA_URL")
  MODEL="${OLLAMA_MODEL:-}"
elif [[ "$LLM_BACKEND" == "claude-cli" ]]; then
  MODEL="${CLAUDE_MODEL:-}"
fi
[[ -n "$MODEL" ]] && ARGS+=(--model-llm "$MODEL")

# Use config.yaml automatically if the user has filled one in (it's gitignored).
# Without one the speakers keep their numbers, and the run says so. With --meeting
# the people come from that meeting, and config.yaml is about the last memo.
CONFIG="$REPO/config.yaml"
# The last --llm-backend counts, as in notetaker.py.
BACKEND="$NOTETAKER_BACKEND"
PREVIOUS=""
# ${1+"$@"} is "$@", and nothing when no flags are left. With `set -u` an old bash,
# such as the one a Mac comes with, may stop there on a bare "$@" or "$*", and
# `for ARG; do` is only another way to write it.
for ARG in ${1+"$@"}; do
  if [[ "$PREVIOUS" == "--llm-backend" ]]; then BACKEND="$ARG"; fi
  if [[ "$ARG" == --llm-backend=* ]]; then BACKEND="${ARG#*=}"; fi
  if [[ "$ARG" == "--meeting" || "$ARG" == --meeting=* ]]; then CONFIG=""; fi
  PREVIOUS="$ARG"
done
if [[ -f "$CONFIG" ]]; then ARGS+=(--config "$CONFIG"); fi

# Forward any extra flags the caller passed (can override the defaults above,
# since notetaker's argparse takes the last value for repeated options).
ARGS+=(${1+"$@"})

echo "▶ DropMemo / process.sh"
echo "  audio   : ${AUDIO:-the files of --me and --them}"
if [[ "$LLM_BACKEND" == "openai" ]]; then
  echo "  backend : openai (Ollama @ $OLLAMA_URL)"
elif [[ "$LLM_BACKEND" == "claude-cli" ]]; then
  echo "  backend : claude-cli (via your subscription)"
else
  echo "  backend : $LLM_BACKEND"
fi
echo "  out-dir : $OUT_DIR"
echo

# A Mac left alone falls asleep in the middle of an hour of work. This holds that
# off until this script ends; closing the lid still sends it to sleep. It must
# not hold on to our output, or the app would wait for more of it.
if command -v caffeinate >/dev/null; then
  caffeinate -i -w $$ >/dev/null 2>&1 </dev/null &
fi

# llm-seam is a private repo, so it is fetched only for the two backends that use
# it, and not being allowed to is no reason to stop: ollama has another way, and
# for claude-cli notetaker.py says what to do, before it starts on the audio.
if [[ "$BACKEND" == "claude-cli" || "$BACKEND" == "ollama" ]]; then
  GIT_TERMINAL_PROMPT=0 "$UV" sync --inexact --project "$REPO" --extra llm-seam --quiet </dev/null ||
    echo "note: llm-seam could not be installed (the reason is above). Going on without it." >&2
fi

# -u keeps python unbuffered so the app's live log view streams in real time.
STATUS=0
"$UV" run --project "$REPO" --quiet python -u "$NOTETAKER" "${ARGS[@]}" || STATUS=$?

# A run that failed half way still has a folder worth opening, once the
# transcript's pipeline.json is in it.
if [[ $STATUS -eq 0 || -f "$OUT_DIR/pipeline.json" ]]; then
  echo
  echo "OUT_DIR=$OUT_DIR"
fi
exit "$STATUS"
