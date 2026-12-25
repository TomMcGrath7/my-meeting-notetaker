#!/usr/bin/env bash
# Builds and tests the Swift core. Works on a Mac with the Swift tools and on Linux with a Swift
# toolchain on PATH or in SWIFT_BIN. Extra arguments go to `swift test` (for example --filter Store).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../MeetingKit"
SWIFT="${SWIFT_BIN:+$SWIFT_BIN/}swift"
command -v "$SWIFT" >/dev/null || { echo "error: no Swift found. On a Mac: xcode-select --install" >&2; exit 1; }
ARGS=(--jobs "${JOBS:-4}")
if [[ "$(uname)" == Linux ]]; then
  # In an agent's sandbox the home folder is read-only and nested sandboxes do not start.
  CACHE="${SWIFTPM_CACHE:-$HOME/.cache/swiftpm-meetingkit}"
  mkdir -p "$CACHE"
  ARGS+=(--disable-sandbox --build-system native --cache-path "$CACHE/cache" --config-path "$CACHE/config" --security-path "$CACHE/security")
fi
exec nice -n 10 "$SWIFT" test "${ARGS[@]}" "$@"
