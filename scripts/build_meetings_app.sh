#!/usr/bin/env bash
#
# build_meetings_app.sh: builds build/Meetings.app, the menu bar app in MeetingKit/Sources/MeetingApp.
# Needs a Mac with macOS 14.4 or newer and Swift 6 (Xcode, or only its command line tools).
#
# Usage:  scripts/build_meetings_app.sh [--install] [--sign "<name of your certificate>"]
#
# --install   also puts it in /Applications, in the place of an older Meetings.app
# --sign      the certificate to sign with, when it is not called "Meeting Notes Local". How to make one, and why,
#             is in MeetingKit/Sources/MeetingMac/Signing.md.
#
# DropMemo is another app and is not touched.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$REPO/build/Meetings.app"
INSTALLED="/Applications/Meetings.app"
# The same for ever: for macOS another id is another app, which has none of the permissions.
BUNDLE_ID="io.github.my-meeting-notetaker.app"

stop() { echo "error: $*" >&2; exit 1; }

INSTALL=0
CERTIFICATE="Meeting Notes Local"
IS_NAMED=0
while (( $# )); do
  case "$1" in
    --install) INSTALL=1 ;;
    --sign) [[ -n "${2:-}" ]] || stop "--sign needs the name of a certificate."; CERTIFICATE="$2"; IS_NAMED=1; shift ;;
    *) stop "\"$1\" is not an option. Usage: scripts/build_meetings_app.sh [--install] [--sign \"<name>\"]" ;;
  esac
  shift
done

[[ "$(uname)" == Darwin ]] || stop "This builds a Mac app, so it needs a Mac."
command -v swift >/dev/null || stop "Swift is not here. Run xcode-select --install, and then this again."
# It may be recording, and its files are about to be replaced.
refuse_while_it_runs() {
  if pgrep -x Meetings >/dev/null; then stop "Meetings is running. Quit it in its menu, and then run this again."; fi
}
refuse_while_it_runs

# --- build -------------------------------------------------------------------
echo "building (the first time takes some minutes)"
swift build -c release --package-path "$REPO/MeetingKit" --product MeetingApp
BUILT="$(swift build -c release --package-path "$REPO/MeetingKit" --show-bin-path)/MeetingApp"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/engines"
cp "$BUILT" "$APP/Contents/MacOS/Meetings"
cp "$REPO/MeetingKit/engines/sherpa_engine.py" "$REPO/MeetingKit/engines/README.md" "$APP/Contents/Resources/engines/"

# --- Info.plist --------------------------------------------------------------
# The three sentences are those of `Permission.reason`. Without its sentence macOS refuses a permission, or ends the
# app when it asks. LSUIElement: in the menu bar only, not in the Dock.
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Meetings</string>
  <key>CFBundleDisplayName</key><string>Meetings</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleExecutable</key><string>Meetings</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.4</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>LSUIElement</key><true/>
  <key>LSMultipleInstancesProhibited</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>Your side of a call is recorded and written down on this Mac.</string>
  <key>NSAudioCaptureUsageDescription</key>
  <string>The other side of a call is recorded and written down on this Mac.</string>
  <key>NSCalendarsFullAccessUsageDescription</key>
  <string>You are asked about taking notes when a call in your calendar begins.</string>
</dict>
</plist>
PLIST
plutil -lint -s "$APP/Contents/Info.plist"

# --- sign --------------------------------------------------------------------
# macOS puts notes of its own on files, in a folder that iCloud keeps for example, and codesign refuses those.
xattr -cr "$APP"
if [[ "$(security find-identity -p codesigning)" == *"\"$CERTIFICATE\""* ]]; then
  echo "signing with \"$CERTIFICATE\" (if macOS asks for the key: your password, then Always Allow)"
  codesign --force --sign "$CERTIFICATE" --identifier "$BUNDLE_ID" "$APP" \
    || stop "Signing did not work. If it says \"no identity found\", see MeetingKit/Sources/MeetingMac/Signing.md."
elif (( IS_NAMED )); then
  stop "There is no certificate \"$CERTIFICATE\". The names you have: security find-identity -p codesigning"
else
  codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
  echo "NOTE: there is no certificate \"$CERTIFICATE\", so this app is signed for this one build only. After the next"
  echo "      build macOS asks for the microphone, the sound and the calendar again, or lets the app record silence"
  echo "      without a word. Making a certificate takes five minutes: MeetingKit/Sources/MeetingMac/Signing.md"
fi
codesign --verify --strict "$APP" || stop "The signature of $APP is not right."
echo "built $APP"

# --- install -----------------------------------------------------------------
if (( ! INSTALL )); then
  echo "  start it:    open \"$APP\""
  echo "  install it:  scripts/build_meetings_app.sh --install"
  exit 0
fi

if [[ -e "$INSTALLED" ]]; then
  THERE="$(plutil -extract CFBundleIdentifier raw "$INSTALLED/Contents/Info.plist" 2>/dev/null || true)"
  [[ "$THERE" == "$BUNDLE_ID" ]] || stop "$INSTALLED is another app (${THERE:-no id}). It stays. Move it away first."
fi
# First beside the old one: when the copy fails, on a full disk for example, the old app is still there.
NEW="/Applications/.Meetings.new.app"
trap 'rm -rf "$NEW"' EXIT
rm -rf "$NEW"
ditto "$APP" "$NEW"
# Once more: the build took minutes.
refuse_while_it_runs
rm -rf "$INSTALLED"
mv "$NEW" "$INSTALLED"
# So that Spotlight and `open -a Meetings` find it at once.
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then "$LSREGISTER" -f "$INSTALLED" || true; fi
mdimport "$INSTALLED" || true
echo "installed $INSTALLED"
echo "  start it:    open \"$INSTALLED\""
