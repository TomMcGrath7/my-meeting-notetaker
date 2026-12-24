# Fork, borrow or build: the live meeting app

Decided on 25 December 2026. Status: accepted, can be overruled by the owner.

## The question

The goal is a self-hosted meeting app that sees a call coming in the calendar, notices a call by the
microphone being in use, asks "do you want to take notes?", shows the transcript live in a small
window, stops by itself, writes the summary with a model on the same Mac, keeps everything in plain
files, and lets other agents read them.

[Anarlog](https://github.com/fastrepl/anarlog) already does much of this and is open source. So: fork
it, borrow parts of it, or build on what is here?

## The answer

**Build, in Swift, on this repo. Borrow named MIT pieces, with their notices. Do not fork Anarlog.**

1. A fork would be a full-time job. It is 853,780 lines of Rust in 5,602 files. In the last five weeks
   between 789 and 4,133 files changed per week, renames not counted twice. One person wrote 1,077 of the 1,227 commits since
   1 October.
2. It would not remove what this repo depends on. Anarlog's own on-device speech recognition is
   speech-swift, the same Swift library this repo already uses.
3. It differs from the goal exactly where it matters most here: its store is a database, not files.
   Writing every meeting to Markdown by itself is part of the paid plan.
4. The parts worth having are small, and their licence allows taking them.

The free official app is worth a week of real calls all the same: it covers most of the list, and what
annoys you there tells what to build first. Switch off usage and crash reports in it (they are on by
default, under Settings, Privacy and data).

## How this was checked

Anarlog was read in a full clone at commit `3756b2a4c` (24 December 2026, version 2.0.21), the others
in shallow clones of the same day. Line counts, commit counts and authors were counted in those clones.
**Nothing from Anarlog was built or run**, and nothing here has run on a Mac yet. Statements from a
vendor's page are marked as such.

## Anarlog in detail

| | |
|---|---|
| Licence | MIT for everything except `enterprise/`, which needs a commercial agreement. MIT only since April 2026; before that AGPL-3.0, then GPL-3.0 |
| Size | 853,780 lines of Rust, 17,197 of Swift |
| People | one main author: 88% of the commits since 1 October |
| Speed of change | 22 versions from 26 November to 23 December |
| Download | 189 MB; needs macOS 15 |
| Telemetry | on by default in the official build; a self-built copy sends none (read in the code, not observed on the network) |

| Wish | Anarlog's free app |
|---|---|
| Asks when a calendar event starts | yes |
| Notices a call by the microphone | yes, after 15 seconds, per app, WhatsApp included in the code |
| Live transcript in a small window | yes, but the live local model is English only according to its maker, although the app offers 25 languages |
| Stops by itself | yes |
| Summary by a local model | yes; a long meeting through Ollama is probably cut off, because no context size is set (from the code, not tested) |
| Everything in files | **no**: SQLite, automatic Markdown is in the paid plan |
| Agents can read it | yes, command line and MCP; no search through transcripts over MCP |
| Starts recording for a planned meeting without a click | paid plan |

Two of its weak spots shaped this design:

- **Word times are invented** on its local path: the text of each 29.5 second piece is laid out at up
  to 0.4 seconds per word, and speakers are then assigned by those times. This repo aligns words for
  real. Keep that.
- **Stopping by itself was wrong for months**: it was removed in March 2026 after false stops, and came
  back later. So here a changed audio device never counts as the end of a call, and silence or the end
  of a calendar event is only a reason to ask.

## Others that were looked at

| | Licence | What it is | Why not simply use it |
|---|---|---|---|
| [amanu](https://github.com/gsamat/amanu) | MIT, Swift, 55,960 lines with tests | the closest relative: per-app call detection, records both sides, plain files | starts recording without asking; practically one author; second speech library |
| [meeting-transcriber](https://github.com/pasrom/meeting-transcriber) | MIT, Swift, 243,549 lines, more than half of them tests | the best "Record, Ignore, Never" question | large; no calendar named in its README |
| [yogurt](https://github.com/FrigadeHQ/yogurt) | MIT, TypeScript | the best rules for when to ask | Electron, 198 MB, database |
| [muesli](https://github.com/Muesli-HQ/muesli) | MIT, Swift | broad feature list | database; open reports of lost system audio |
| [meetily](https://github.com/Zackriya-Solutions/meetily) | MIT, Rust | the best known | call detection and MCP are in the paid version |
| [Biscotti](https://github.com/scosman/Biscotti) | PolyForm Perimeter | matches much of the list | the licence forbids a competing product: do not copy |
| [akou](https://github.com/GeiserX/akou) | GPL-3.0 | closest architecture | copying code would put this repo under the GPL |

## What is borrowed

Ideas are free to rebuild. Where code is taken over, the file names its source and commit, and
`THIRD_PARTY_NOTICES.md` carries the licence text.

| From | What |
|---|---|
| Anarlog, `crates/detect` and `meeting/schedule/auto_stop.rs` | which process holds the microphone, waiting 5 seconds before believing that a call ended, a second call app taking over, reading Teams' power assertion because Teams keeps the microphone open |
| Anarlog, `tools/meeting-capture` | recording one app and its helper processes, rebuilding the tap after a device change |
| Anarlog, `meeting/ai/condense.rs` | summarising a long meeting in parts |
| amanu | one folder per meeting, a crash-safe recording format, its list of pitfalls |
| meeting-transcriber | the question with Record, Ignore and Never |
| yogurt | only a click starts a recording; the calendar never stops one |

## Swift or Rust

**Swift.** The reasons, in order of weight:

1. What makes this app hard is Apple's own interfaces: Core Audio process taps, EventKit,
   notifications, a floating panel. In Swift they are called directly.
2. The speech library is Swift. Anarlog, which is written in Rust, wraps it in a Swift package too.
3. DropMemo, the app that exists here, is Swift.
4. The numbers below give no reason to pay for the detour.

### Measured, on Linux

On an x86 server with Swift 6.4.4 and Rust 1.101, 200 made-up one-hour meetings (108 MB of JSON, 9,000
words each): read, merge into speaker turns, index, 1,000 searches. Median of five runs that alternated
between the two; both gave the same checksum. The machine was busy, so processor time counts, not
elapsed time. **None of this was measured on a Mac.**

| | Rust | Swift |
|---|---|---|
| Carefully written, processor time | 1.4 s | 1.7 s |
| Carefully written, most memory used | 13 MB | 21 MB |
| Written with the usual libraries, processor time | 2.4 s | 14.3 s, of which 12.5 s reading JSON |
| Written with the usual libraries, most memory used | 15 MB | 28 MB |
| One hour of sound, resampled and level-metered | 2.8 to 3.1 s | 2.8 to 4.3 s |
| Memory while idle | 2 MB | 8 MB, 16 MB with Foundation |
| Program size (Swift's runtime is part of macOS) | 0.4 MB | 0.06 MB |

What that means:

- Swift costs about 10 MB of memory and, per one-hour meeting, about 60 milliseconds to read its JSON.
- A speech model takes about 1 to 3 GB and a local language model about 5 GB and more (published figures
  of their makers). So what matters is never holding both at once, in a process that ends. That is the
  same in either language.
- One consequence for the code: do not read every transcript with `JSONDecoder` for a search. Keep an
  index that can be thrown away and rebuilt.

### Published, for real apps

| App | Built with | Download | Memory while idle |
|---|---|---|---|
| Anarlog 1.4 | Rust and web views (Tauri) | 214 MB | 985 MB |
| Anarlog 2.0 | Rust, native window library (GPUI) | 189 MB | 52 MB |
| amanu 0.6.7 | Swift | 27 MB | not published |
| meeting-transcriber 0.11 | Swift | 20 MB | not published |

Anarlog's memory figures are its maker's own, without a recording or a model running. The fall from 985
to 52 MB is not Rust against something else, because both versions are Rust: it is a native window
against web views. A native Swift window avoids the web view just the same.

### What Rust would add in work

Anarlog's Rust app ships six Swift packages as bridges to Apple's interfaces. Two of them had the same
module name, which crashed Apple's speech recognition at every live start until December 2026. Its
speech bridge changes the Swift library's source while building. In return Rust has one real advantage:
its calls to Apple's interfaces can be type-checked on Linux. Swift's cannot, so here everything that
does not need a Mac lives in a package without any Apple import, which is built and tested on Linux.

## What would change this decision

- The Mac trial shows that recording one app with its helpers does not catch WhatsApp or Safari, and
  Anarlog does it better: then take over more of its Swift capture package (MIT).
- Anarlog makes plain files its store and frees automatic export: then a small bridge to this
  repo's pipeline is less work than a second app.
- The app has to run on Windows as well: then the core's language is worth a new look.
