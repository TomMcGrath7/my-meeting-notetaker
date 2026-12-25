# The first try on a Mac

All of this builds on a Mac and passes its tests there (25 December 2026, macOS 26.4, Swift 6.2). But nobody has
started the app or seen it on a screen, and no test uses a real microphone, call or calendar. So go step by step, the smallest thing that can fail first, and stop at the first step that does not do
what "Good" says. Steps 1 to 6 take about half an hour. You need an Apple Silicon Mac with macOS 14.4 or newer.

Every block is one paste into Terminal and starts with `cd ~/GitHub/my-meeting-notetaker`. **Change this line if
your copy is somewhere else.** If you use DropMemo, it knows where your copy is:

```bash
/usr/libexec/PlistBuddy -c "Print :DMRepoPath" /Applications/DropMemo.app/Contents/Info.plist
```

**When something fails:** copy what the Terminal said, and the number of the step, to whoever (or whichever agent)
fixes it. Look through it first if it comes from step 4 or later: it may hold names and titles of meetings.

## 1. Get the code

```bash
cd ~/GitHub/my-meeting-notetaker
sw_vers -productVersion && swift --version
git status --short
git switch main && git pull
```

- **Good:** macOS 14.4 or higher, Swift 6.2 or higher, and "up to date" at the end.
- **"command not found: swift", or a Swift below 6.2:** `xcode-select --install`, or the newest Xcode or command line
  tools in System Settings > General > Software Update.
- **"Your local changes would be overwritten":** the list of `git status` shows them. `git stash` puts them aside,
  `git stash pop` brings them back later.

## 2. Build the command line tool, and let it look around

This is the smallest part that needs a Mac. It records nothing.

```bash
cd ~/GitHub/my-meeting-notetaker/MeetingKit
swift build -c release --product meetings 2>&1 | tee ~/meetings-build.txt
.build/release/meetings doctor
```

- **Good:** `Build complete!`, then lines that begin with `ok` or `note`. "There are no meetings yet" is right.
- **Lines with `error:`** are not expected with Swift 6.2 or newer. Pass on what this prints:
  `grep "error:" ~/meetings-build.txt | sort -u`
- **A line with `BAD`** says itself what to do.

## 3. Watch a call without recording it

Run this, then call somebody with WhatsApp on this Mac for half a minute, and hang up. Ctrl-C ends it.

```bash
cd ~/GitHub/my-meeting-notetaker/MeetingKit
.build/release/meetings watch
```

- macOS asks whether Terminal may see your calendar. Yes shows your meetings here; no is fine too.
- **Good:** "WhatsApp uses the microphone", 3 to 20 seconds later "WOULD ASK: Take notes of ...", and after the call
  "WhatsApp let go of the microphone".
- **No line about WhatsApp:** pass on everything it printed.
- **"Not a program I know":** also pass it on. The app would still ask, only later.

## 4. Make a certificate, once

Without it macOS takes every new build for another app, asks for all permissions again, or lets the app record
silence without a word. It takes five minutes and costs nothing: follow "Make the certificate, once" in
[Signing.md](Sources/MeetingMac/Signing.md), with the name `Meeting Notes Local`. Then:

```bash
security find-identity -p codesigning
```

- **Good:** the list has `"Meeting Notes Local"`.
- **You want to skip this:** the app works without it, but do it before your second build.

## 5. Build the app and start it

```bash
cd ~/GitHub/my-meeting-notetaker
scripts/build_meetings_app.sh --install 2>&1 | tee ~/meetings-build.txt
codesign -d -r- /Applications/Meetings.app
open /Applications/Meetings.app
```

- If macOS asks whether codesign may use a key: your password, then "Always Allow".
- **Good:** `installed /Applications/Meetings.app`, a line with `certificate leaf`, a window "Meetings Settings", and a
  small wave in the menu bar at the top right. Click it: "Waiting for a call". The app has no icon in the Dock.
- **In the settings window, from the top:** "Allow..." for the microphone, "Test the Sound" for the sound of this Mac,
  "Allow..." for the calendar, and your name. macOS asks each time; its question can be behind another window. The
  first sound test may say "not allowed" while macOS is still asking: answer, and test again. All three should
  end as "allowed". The calendar may stay off: then calls have no title.
- **`cdhash` in place of `certificate leaf`:** it was built without the certificate, see step 4.
- **Lines with `error:`:** as in step 2.
- **No wave in the menu bar:** on a Mac with a notch it can be hidden behind the notch when there are many icons. Run
  the `open` line once more: if the settings window comes, the app runs, and quitting a few other menu bar apps
  makes room. If nothing comes, this shows why the app ended (Ctrl-C ends the app):
  `/Applications/Meetings.app/Contents/MacOS/Meetings`. Use that only to read the error, never to record: started
  like this the app has the permissions of Terminal.

## 6. A test of two minutes

This shows whether both sides are heard. Play a video with speech in the browser, without headphones first.

1. Click the wave, then "Start Recording".
2. If macOS asks for something now, allow it.
3. Talk for a minute while the video plays, then be quiet and let the video talk. In the window at the side both
   bars must move: "You" when you talk, "Others" with the video.
4. Type a word in the field for your own notes.
5. Click the circle with the time, where the wave was, then "Stop Recording". Open the meeting under "Last Meetings".

```bash
cd ~/GitHub/my-meeting-notetaker/MeetingKit
.build/release/meetings show last
open "$(.build/release/meetings path last)"
```

- **Good:** the folder holds `audio/me.wav` with your voice, `audio/them.wav` with the video, both of the same length,
  and `notes.md` with your word. There is no transcript yet: that is step 7.
- **"Others" stays empty:** System Settings > Privacy & Security > Screen & System Audio Recording (on macOS 14:
  Screen Recording). Meetings must be on, in the lower list, "System Audio Recording Only". Then quit it and start
  it again.
- **The switch is on and it is still silent:** take Meetings out of the list with the minus button, start it again,
  and allow it again. The switch then belonged to an older build.
- **"You" stays empty:** the same under Microphone.

Then try the real thing: leave the app running and call somebody with WhatsApp. **Good:** a small panel asks whether to
take notes, the button "Take Notes" starts the recording, and it stops by itself a few seconds after you hang up. Tell
the other person that you record: in many countries you must.

## 7. Text while people talk: the live engine

Without it the app records both sides, but writes no text, and then there is nothing to summarise either. The free
engine downloads 0.5 GB, takes 0.8 GB on the disk and 1 GB of memory during a call. More about it:
[engines/README.md](engines/README.md).

```bash
cd ~/GitHub/my-meeting-notetaker
E=~/.local/share/meetingkit
M=sherpa-onnx-nemotron-3.5-asr-streaming-0.6b-560ms-int8-2026-06-11
python3 -m venv $E/engine
$E/engine/bin/pip install sherpa-onnx numpy
curl -fL -o $E/model.tar.bz2 https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/$M.tar.bz2
tar xjf $E/model.tar.bz2 -C $E && rm $E/model.tar.bz2
$E/engine/bin/python MeetingKit/engines/sherpa_engine.py --model $E/$M --self-test && echo WORKS
```

- **Good:** `WORKS` at the end, after about a minute.

Then quit Meetings, and tell it about the engine. This adds one key to the settings and leaves the others as they are:

```bash
python3 - <<'END'
import json, pathlib
file = pathlib.Path("~/Meetings/settings.json").expanduser()
settings = json.loads(file.read_text()) if file.exists() else {}
folder = "~/.local/share/meetingkit/"
settings["engine"] = [folder + "engine/bin/python",
                      "/Applications/Meetings.app/Contents/Resources/engines/sherpa_engine.py",
                      "--model", folder + "sherpa-onnx-nemotron-3.5-asr-streaming-0.6b-560ms-int8-2026-06-11"]
file.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
file.write_text(json.dumps(settings, indent=2, ensure_ascii=False) + "\n")
print("written to", file)
END
```

Start Meetings and do step 6 again. **Good:** lines appear in the window a second or two after they are spoken, and
they are in the transcript afterwards. Many lines that say something is missing mean that the Mac cannot keep up; the
sound is complete all the same.

## 8. A summary, made on this Mac

This needs [Ollama](https://ollama.com). The first line shows the models you have.

```bash
cd ~/GitHub/my-meeting-notetaker/MeetingKit
ollama list
ollama pull qwen3:8b
.build/release/meetings summarise last --model qwen3:8b
.build/release/meetings summary last
```

- `qwen3:8b` takes 5 GB on the disk and, reckoned and not measured, up to 10 GB of memory while it writes. If you have
  another model already, leave out the line with `pull` and use its name.
- **Good:** a summary whose points end in numbers like `[12]`: the lines of the transcript they come from.
- **"Nothing was said that could be summarised":** the last meeting has no transcript. Do step 7 first, and record again.
- **To have it made after every call:** click the wave, "Settings...", and choose the model under "Model for summaries".
  All other settings are in the [README](README.md#settings).

## 9. Ask an agent about your meetings

```bash
cd ~/GitHub/my-meeting-notetaker/MeetingKit
claude mcp add meetings -- "$PWD/.build/release/meetings" mcp
claude mcp list
```

- **Good:** `meetings` is in the list as connected. Then ask in Claude Code: "What did we agree on in my last meeting?"
- It can only read. But what it reads goes to the company behind that agent, and it is what other people said: think
  before you give the same agent tools that send, pay or delete.

## Good to know

- **The live window is on your screen like any other.** If you share the whole screen, the others see it. Share one
  window, or close it: the recording goes on, and "Show the Live Window" in the menu brings it back.
- **Start with the Mac:** System Settings > General > Login Items, plus, Meetings.
- **Quit it before you build again.** The script refuses while the app runs, because it may be recording.
- **Everything is in `~/Meetings`.** To remove the app, throw away `/Applications/Meetings.app`; the meetings stay.

## What was tested, and what was not

As of 25 December 2026. "Tested" means that all parts together were built on Linux and passed the whole suite there
(`scripts/swift_test.sh`). On a Mac the same suite passed on that day, but for one test that was left out because it looks
at which programs use the microphone (`watchRunsUntilCtrlC`).

| Part | On Linux | On a Mac |
|---|---|---|
| Files of a meeting, calendar, when to ask and to stop | tested | tested |
| Recording to files, live transcript, starting the engine | tested, with simulated calls | tested, with simulated calls |
| `sherpa_engine.py` | run with real recordings; too slow for two people at once on a busy machine | never |
| Summaries, search, `meetings`, the server for agents | tested with made-up answers; no real model yet | the same |
| `Director`, settings, `watch`, `record`, `import` | tested, with simulated calls | tested, with simulated calls |
| Microphone, sound of the Mac, calendar, permissions | their rules are tested; the code that talks to macOS cannot be built there | the rules are tested, the rest builds; never tried with real sound, a real calendar or a real question from macOS |
| The app: menu, question, live window, settings | cannot be built there | builds, never run |
| `build_meetings_app.sh` | read by a checker for shell scripts | ran to the end without `--install` |
