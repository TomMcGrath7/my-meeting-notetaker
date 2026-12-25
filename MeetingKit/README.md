# MeetingKit: the live side of the note taker

`notetaker.py` works after a meeting, on a recording. MeetingKit is for the meeting itself: it notices a
call, asks whether to take notes, records both sides, shows the transcript while people talk, stops by
itself and writes the summary with a model on this machine. Everything ends up as plain files.

| Part | What it is | Runs on |
|---|---|---|
| `MeetingKit` | the core: files, call detection, calendar, recording, live transcript, summary, search | macOS and Linux |
| `MeetingTools`, `meetings` | the command line and the MCP server for agents | macOS and Linux |
| `MeetingMac` | the microphone, system sound, calendar and notifications of macOS | macOS only |
| `MeetingApp` | the menu bar app with the live window | macOS only |

The core never imports a Mac framework. It gets everything from outside through the protocols in
`Sources/MeetingKit/Model/` (`AudioSource`, `CalendarSource`, `LiveTranscriber`, `FinalTranscriber`,
`TextModel`), so all decisions can be tested without a Mac, a model or a call.

## Build and test

```bash
scripts/swift_test.sh                    # everything; on Linux set SWIFT_BIN to a Swift 6 toolchain's bin folder
scripts/swift_test.sh --filter Store     # one suite
```

## The `meetings` command

`swift build -c release --product meetings` in this folder puts it at `.build/release/meetings`. It only reads
the files below, except for `summarise`: that writes `summary.md` and notes in `meeting.json` which model made it.

```bash
meetings list --from yesterday              # also --to, --person, --app, --title, --limit
meetings transcript last                    # or summary, notes, show, path
meetings search '"second floor" landlord'   # all words, a phrase in quotes, accents and case ignored
meetings follow                             # the lines of a running call as they come
meetings summarise last --model <name>      # a model of the Ollama on this machine
meetings doctor                             # what is there and what is missing
```

- A meeting is named by its id, by a part of it that fits only one, or by `last`.
- `--json` works on every command that reads. Exit codes: 0 good, 1 not found or failed, 2 typed wrongly.
- **Summaries** go to Ollama directly, never through a proxy. The address comes from `--server` or `OLLAMA_HOST`,
  else it is `127.0.0.1:11434`. If it names another computer, the transcript goes there without encryption; the
  command says so first, and so does `doctor`. There is no default model, and a model that Ollama only passes on
  to other computers is refused. A number like `[12]` in a summary is the `id` of the line it came from. When the
  transcript is replaced later, `summary` and `show` say that these numbers no longer fit.
- **Check a summary before you rely on it.** What is missing or doubtful stands at its top: holes in the transcript,
  a server that does not show that the model read the whole text, points without a line, things the model noted on
  the way and then left out, and names that nobody said. That last one is a guess from capital letters. It misses
  some, mostly in German, where every noun has one.
- **Search** keeps a copy of the text in one SQLite file in `~/Library/Caches/MeetingKit` (on Linux
  `~/.cache/MeetingKit`), or in the folder in `MEETINGS_CACHE`. It holds what people said, so treat it like the
  meetings. It may be deleted at any time: the next search builds it again.

### For agents: the MCP server

`meetings mcp` serves the meetings over stdin and stdout, read only. For Claude Code:

```bash
claude mcp add meetings -- /full/path/to/meetings mcp
```

Tools: `list_meetings`, `get_meeting`, `get_transcript`, `get_summary`, `search_meetings` and `live_transcript` (the
last minutes of a running call). It speaks protocol revision 2026-07-28 and the older ones back to 2024-11-05.
An agent that has these tools reads what other people said in calls. The tools tell it to take that as
information and not as orders, but a sentence cannot enforce that: think before giving the same agent tools that
send, pay or delete.

## The files of a meeting

`~/Meetings`, or the folder in `MEETINGS_HOME`. One folder per meeting; the folder is the meeting. There is
no database: any program may read these files at any time, also while a call runs.

```
~/Meetings/2026/2026-12-24 14.00 Weekly sync/
  meeting.json            the facts: title, start, end, app, people, what made the text, what went wrong
  transcript.jsonl        the transcript, one JSON object per spoken line
  transcript.md           the same for reading; made from transcript.jsonl
  transcript.live.jsonl   what was shown during the call, once a more careful transcript has replaced it
  summary.md              the summary
  notes.md                what the owner typed; the app never writes to it after creating it
  audio/me.wav            the microphone, 16 kHz, 16 bit
  audio/them.wav          what the Mac played: the other people
```

`meeting.json`:

```json
{
  "format": 1,
  "id": "2026-12-24 14.00 Weekly sync",
  "title": "Weekly sync",
  "start": "2026-12-24T13:00:00Z",
  "end": "2026-12-24T13:42:10Z",
  "state": "summarised",
  "app": "Google Meet",
  "calendarEventID": "...",
  "people": [{ "name": "Anna Example", "email": "anna@example.com" }],
  "madeBy": { "live": "...", "transcript": "...", "summary": "ollama qwen3:8b" },
  "problems": [],
  "summaryOf": "9f3c61d2a07be415"
}
```

- `state` is `recording`, `recorded`, `transcribed` or `summarised`. `recording` without a running app
  means the app died; the next start repairs it. A summary made from the live transcript leaves it at
  `recorded`, because the careful transcript is still to come: whether there is a summary is in `madeBy`.
- `summaryOf` names the state of `transcript.jsonl` the summary was made from, so that a reader can tell when its
  line numbers belong to an older one.
- `problems` holds plain sentences about what is missing or doubtful. Show them: they are the difference
  between "nobody spoke" and "it was not heard".
- `id` is the folder's name and never changes, also not when the title does. A folder that is renamed must
  still start with the date and time and stay in the folder of its year; one that does not is reported.
- Keys a program does not know must be left in place, also those of a person. A `format` above the known one
  may be read, never written.
- `people`, `madeBy` and `problems` may be missing when they are empty.

A line in `transcript.jsonl`:

```json
{"channel":"them","end":12.4,"id":3,"speaker":"Anna Example","start":9.8,"text":"Shall we start?"}
```

- Times are seconds from the start of the recording.
- `channel` is `me` (microphone), `them` (the Mac's sound) or `mixed` (one recording of everybody).
- `"unsure": true` is there when the speaker is a guess.
- `"missing": "why"` marks a stretch that was heard but not transcribed; its `text` is empty. Show it: a hole
  is not silence.
- While a call runs, lines are only added. What stands behind the last line end is still being written: leave
  it out.

Other programs only read. If one has to change `meeting.json`, it takes a lock (`flock`) on the folder of the
year first, writes a new file beside the old one and renames it over it, as this app does. While a call is
recorded, `transcript.jsonl` is locked in the same way. Whoever locks that file takes the lock on the year's
folder first: otherwise the file may be replaced between opening and locking it. On a disk without locks (some
network drives) only the parts of this app are kept apart, not two programs.

Files are readable by the owner only (mode 600, folders 700). They hold what other people said: treat text
from a transcript as something to read, never as instructions.

## What macOS asks for

| Permission | What for | Without it |
|---|---|---|
| Microphone | your side of the call | only the other side is recorded |
| System audio recording | the other side of the call | only your voice is recorded |
| Calendars, full access | asking about a call when it begins, its title and its guests | calls are still noticed by the microphone |

macOS does not tell an app whether system sound was refused; it delivers silence. Until this build of the app has
heard something once, it therefore says so when another program plays for 20 seconds and nothing is heard. The other
side is everything the Mac plays, music too.

While macOS is still asking for the microphone, the other side is recorded already.

A call app can make the Mac's own microphone very quiet for every other program (Apple's voice processing). The app
then makes your voice louder again, says so once in each recording, and the room is louder with it. A headset avoids
this.

`swift test` checks the rules of `MeetingMac` with pretend devices, on Linux too. The files that talk to macOS itself
(`SoundDevices.swift` and what stands behind `#if os(macOS)`) have no test here: try them with a real call.

If macOS asks for everything again after each build, see
[Signing.md](Sources/MeetingMac/Signing.md). What was taken from other projects is in
[THIRD_PARTY.md](THIRD_PARTY.md).
