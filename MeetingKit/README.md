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
  "problems": []
}
```

- `state` is `recording`, `recorded`, `transcribed` or `summarised`. `recording` without a running app
  means the app died; the next start repairs it.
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

## When it asks, records and stops

`CallWatcher` (in `Sources/MeetingKit/Detection/`) decides this and nothing else does. It has no clock: hand
it everything that happens, with its time, and carry out what it returns.

```swift
var watcher = CallWatcher(settings: settings)
for action in watcher.handle(.micUsers(users), at: now) { ... }   // also .tick once a second, always
```

- **It asks** a minute before a meeting in the calendar that has a link or guests, and when an app holds the
  microphone: 3 s for a call app, 15 s for a browser or an unknown app, and for a messenger 3 s with sound or
  20 s without, since that may be a voice message. One call gets one question, whoever saw it first. There
  are three exceptions: a call in an app that the event does not name is asked about also after a "not now" to
  the event; a question of the calendar that nobody answered comes once more when the call begins; and a
  recording that ended, or a question that got a no or no answer, more than a minute before a meeting does not
  count for that meeting. When the app lets go of the microphone its question goes too, unless it is time to ask
  about the meeting anyway.
- **"Not now"** is for this call. For a meeting it covers every call that seems to belong to it and begins no
  later than 15 minutes after its start, or within 5 minutes after the last one was left. Said more than a minute
  before the meeting it covers only the call in that app, for 5 minutes: the calendar still asks, unless that call
  runs on. A call that is in no calendar counts as a new one once a call app has let go for 5 s, or a browser for
  2 minutes.
- **It records** only after a yes, a press on "record", or for an app whose rule is `always`. A yes to the
  question of the calendar starts at once, also when nobody has joined yet.
- **It stops** when a call app has let go of the microphone for 5 s. A browser may only be muted, so there it
  asks, and stops after 30 s without an answer. It asks in the same way about a call app when the recording was
  started by hand, when the owner said "go on" after its app had let go, or when it was started from the calendar
  before the call and either the meeting is less than 5 minutes old or its link is not one of this app. When it is
  not clear that the app carries the call, as with a web page used during a meeting in a room, it asks and goes on
  until there is an answer. Silence for 10 minutes and the end in the calendar are only reasons to ask. Sleep ends
  a recording. A press on "stop" is a no to the recorded call only: another app on the microphone is asked about
  next. That press never starts a recording, so an app whose rule is `always` gets a question too if it is on the
  microphone at that moment.
- **Two calls in a row** become two meetings when the app is off the microphone for 5 s between them. Another
  call app that takes over within that time continues the same recording, unless its link belongs to a later
  event, which may be joined up to 15 minutes early, or the calendar has a next event for it. If a browser is gone
  for 5 s and comes back when the next event begins, it asks whether this is the next call, and records on until
  there is an answer. A browser that never lets go stays one recording, and so do two calls that run at the same
  time.
- **A recording without an app** is one of a meeting in a room, or one that the owner told to go on after its app
  had let go. Any call app or browser joins it once it has held the microphone for its usual time, also when the
  event has the link of another app. If that call belongs to the next event, it asks whether this is the next call.
  The app is not named as part of the recording until the owner says "go on" or the question goes, which it does
  when that one event is over or cancelled.
- **The ticks are its clock.** Only a tick can set the time back. Anything else that comes with an earlier time is
  taken as late news and counts from the last tick.
- `CallWatcher.Settings` holds all these times, and `rules`: `ask`, `always` or `never` for each app, by the
  ids in `KnownApps.swift`. That file also lists what is never a call, such as dictation and recorders.

Events come from any `CalendarSource`. `ICSCalendar` reads `.ics` files, with repeating events and time
zones; what it cannot read is in `problems` as plain sentences, which should be shown. `JoinLink` finds the
link to a call in an event and only knows the services in its list; a link it does not know counts as none.
