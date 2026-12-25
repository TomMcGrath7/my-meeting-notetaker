# Code and lessons from others

MeetingKit has no package dependencies. These parts were written after the work of others. All of it is under
the MIT License, whose text is at the end.

| From | Commit | What | Where it is here |
|---|---|---|---|
| Anarlog, https://github.com/fastrepl/anarlog, `tools/meeting-capture/Sources/CaptureCore/CallAudio.swift` and `AudioTrack.swift` | `3756b2a4c7c2dc6d374704cf06a67b8f9d77d8c8` | how to tap the Mac's sound in a private device of its own, how to change a tap that runs, when to open it again, and how to place sound on one clock | `Sources/MeetingMac/SoundDevices.swift`, `SoundRules.swift`, `CallSound.swift` |
| Anarlog, `crates/detect/src/list/macos.rs` | the same | the end of a Teams call is read from the note with which Teams keeps the Mac awake | `Sources/MeetingMac/MicUse.swift` |
| amanu, https://github.com/gsamat/amanu, `Sources/amanu/Audio/AudioProcesses.swift` and `Setup/Permissions.swift` | `968ee277d4efd19d4a23deaa1738d2ae4661c02e` | which questions to Core Audio are cheap enough to repeat, and trying the permission for system sound with a tick | `Sources/MeetingMac/MicUse.swift`, `SoundDevices.swift`, `Permissions.swift` |
| Meeting Transcriber, https://github.com/pasrom/meeting-transcriber, `Detection/PowerAssertionDetector.swift` | `03b7dd5fe81f76790cc6c9df60718df371d350a9` | how macOS lists the keep-awake notes of all programs; that the microphone must be opened before the tap | `Sources/MeetingMac/MicUse.swift`, `CallSound.swift` |
| Meeting Transcriber, `tools/audiotap/Sources/MicRawArrayGain.swift` and `MicRawArrayDetector.swift` | the same | how to recognise a built-in microphone that delivers raw, far too quiet sound, and how to make it louder | `Sources/MeetingMac/SoundRules.swift`, `SoundDevices.swift` |

Anarlog's meeting capture is itself a port from Char, by the same company (commit
`d4608723d8ac328ab91091803a08c4585a0dc244`), which it allowed under the MIT License on 2026-11-19.

## Copyright notices

- Anarlog: Copyright (c) 2023-present Fastrepl, Inc.
- amanu: Copyright (c) 2026 Andrew Jones, Copyright (c) 2026 Samat Galimov
- Meeting Transcriber: Copyright (c) 2025 pasrom

## MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
