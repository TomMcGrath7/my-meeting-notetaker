#if os(macOS)
import CoreAudio
import Darwin
import Foundation
import IOKit.pwr_mgt
import MeetingKit

// Two lessons here come from others, both MIT, see THIRD_PARTY.md; the code is our own.
// amanu (`AudioProcesses.swift`): ask who runs input first, and only then for names. Asking every
// silent program for its name every second made macOS's audio service grow without end.
// Anarlog (`crates/detect/src/list/macos.rs`): the end of a Teams call is read from its power note.

/// Which programs use the microphone, read from Core Audio. Never holds this app itself.
///
/// macOS tells us when a device or the list of programs changes, but not every change arrives, so a slow
/// look every 1.5 s is the net underneath. While no microphone runs, that look asks each input device one
/// question and nothing else.
///
/// Safe to share between threads: everything that changes is only touched on `queue`.
public final class MicUse: MicUseSource, @unchecked Sendable {
    private let queue = DispatchQueue(label: "meetingkit.mic-use", qos: .utility)
    private let found = Broadcast<Set<MicUser>>(keeping: 1)
    private let ended = Broadcast<String>(keeping: 0)

    private var timer: DispatchSourceTimer?
    private var systemWatches: [PropertyWatch] = []
    private var inputs: [AudioObjectID: PropertyWatch] = [:]
    private var known: [AudioObjectID: AudioProgram] = [:]
    private var last: Set<MicUser>?
    private var teams = TeamsCall()
    private var looks = 0

    public init() {
        queue.async { [weak self] in
            guard let self else { return }
            self.listen()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: 1.5, leeway: .milliseconds(300))
            timer.setEventHandler { [weak self] in self?.look() }
            timer.resume()
            self.timer = timer
        }
    }

    deinit { timer?.cancel() }

    public var users: AsyncStream<Set<MicUser>> { found.listen() }

    /// The bundle id of an app whose call is over although it keeps the microphone open. Only Teams does
    /// that. It comes about 20 s after the call; from then on `users` leaves Teams out until its next call.
    public var endedCalls: AsyncStream<String> { ended.listen() }

    // MARK: looking (all on `queue`)

    private func listen() {
        known = [:]
        inputs = [:]
        systemWatches = []   // the old ones go before the new ones come
        systemWatches = [
            PropertyWatch(HAL.system, kAudioHardwarePropertyProcessObjectList, on: queue) { [weak self] in
                self?.look()
            },
            PropertyWatch(HAL.system, kAudioHardwarePropertyDevices, on: queue) { [weak self] in
                self?.findInputs()
                self?.look()
            },
            // macOS restarted its audio service: it has forgotten everybody who listened.
            PropertyWatch(HAL.system, kAudioHardwarePropertyServiceRestarted, on: queue) { [weak self] in
                // Not here and now: that would end the watch that is just calling.
                self?.queue.async { [weak self] in self?.listen() }
            },
        ]
        findInputs()
    }

    private func findInputs() {
        guard let devices = HAL.list(HAL.system, kAudioHardwarePropertyDevices) else { return }
        let now = Set(devices.filter { HAL.hasInput($0) })
        inputs = inputs.filter { now.contains($0.key) }
        for device in now where inputs[device] == nil {
            inputs[device] = PropertyWatch(device, kAudioDevicePropertyDeviceIsRunningSomewhere, on: queue) {
                [weak self] in self?.look()
            }
        }
    }

    private func look() {
        looks += 1
        if looks % 20 == 0 { findInputs() }   // every half minute, in case a device came without a word
        let running = inputs.keys.contains { HAL.isOn($0, kAudioDevicePropertyDeviceIsRunningSomewhere) }
        // No answer about the programs: macOS is busy with itself. That is not the end of a call.
        guard var users = running ? readUsers() : [] else { return }
        if let user = users.first(where: { TeamsCall.isTeams($0.bundleID) }) {
            if looks % 3 == 0, let inCall = teamsSaysItIsInCall(),
               teams.hasEnded(inCall: inCall, at: ProcessInfo.processInfo.systemUptime) {
                ended.send(user.bundleID)
            }
            // Taken out until its next call, which would go unnoticed if Teams never seemed to stop.
            if teams.isOver { users = users.filter { !TeamsCall.isTeams($0.bundleID) } }
        } else {
            teams = TeamsCall()   // Teams let go of the microphone by itself
        }
        if users != last {
            last = users
            found.send(users)
        }
    }

    private func readUsers() -> Set<MicUser>? {
        guard let objects = HAL.list(HAL.system, kAudioHardwarePropertyProcessObjectList) else { return nil }
        let recording = objects.filter { HAL.isOn($0, kAudioProcessPropertyIsRunningInput) }
            .compactMap(program).filter { !$0.isThisApp }
        if recording.isEmpty { return [] }
        let playing = objects.filter { HAL.isOn($0, kAudioProcessPropertyIsRunningOutput) }.compactMap(program)
        let alive = Set(objects)
        known = known.filter { alive.contains($0.key) }
        return micUsers(recording: recording, playing: playing)
    }

    /// Who a process object is. Asked once and remembered, see the note at the top of this file.
    private func program(_ object: AudioObjectID) -> AudioProgram? {
        if let program = known[object] { return program }
        guard let pid = HAL.read(object, kAudioProcessPropertyPID, as: pid_t(0)) else { return nil }
        let program = AudioProgram(pid: pid, bundleID: HAL.text(object, kAudioProcessPropertyBundleID),
                                   path: programPath(pid), thisApp: (getpid(), Bundle.main.bundleIdentifier),
                                   bundleOf: { Bundle(path: $0)?.bundleIdentifier })
        known[object] = program
        return program
    }
}

// MARK: - Small rules, free of macOS's state

/// A program that Core Audio knows about.
struct AudioProgram: Equatable {
    /// What `MicUser.bundleID` will say: the id Core Audio gives; else that of the app the program sits in;
    /// else its path.
    var bundleID: String
    var name: String?
    /// The same for all helpers of one app: Chrome may record in one process and play in another.
    var owner: String
    var isThisApp: Bool

    init(pid: pid_t, bundleID: String?, path: String?, thisApp: (pid: pid_t, bundleID: String?),
         bundleOf: (String) -> String?) {
        let app = path.flatMap(outermostApp)
        self.bundleID = bundleID ?? app.flatMap(bundleOf) ?? path ?? "process \(pid)"
        name = (app ?? path).map { ($0 as NSString).lastPathComponent }
            .map { $0.hasSuffix(".app") ? String($0.dropLast(4)) : $0 }
        owner = app ?? self.bundleID
        isThisApp = pid == thisApp.pid || self.bundleID == thisApp.bundleID
    }
}

/// "/Applications/Google Chrome.app" for a helper deep inside it.
func outermostApp(_ path: String) -> String? {
    guard let end = path.range(of: ".app/") else { return nil }
    return String(path[..<end.lowerBound]) + ".app"
}

func micUsers(recording: [AudioProgram], playing: [AudioProgram]) -> Set<MicUser> {
    let owners = Set(playing.map(\.owner))
    return Set(recording.map {
        MicUser(bundleID: $0.bundleID, name: $0.name, isPlaying: owners.contains($0.owner))
    })
}

/// Teams keeps the microphone open after a call. What does end with the call is the note with which it keeps
/// the Mac awake, "Microsoft Teams Call in progress".
struct TeamsCall {
    /// Anarlog's figure. The note can be gone for a moment during a call, and stopping late costs less than
    /// stopping early.
    static let patience = 20.0
    private var lastSeen: Double?
    /// After the end of a call, until the note is back. A Teams that never showed the note is taken to be in
    /// a call for as long as it holds the microphone.
    private(set) var isOver = false

    static func isTeams(_ bundleID: String) -> Bool { bundleID.lowercased().hasPrefix("com.microsoft.teams") }

    /// Whether the texts of all keep-awake notes contain the one of a Teams call.
    static func isInCall(notes: [String]) -> Bool {
        notes.contains { $0.lowercased().contains("teams call in progress") }
    }

    /// True once for each call: when its note has been gone for `patience` seconds.
    mutating func hasEnded(inCall: Bool, at now: Double) -> Bool {
        if inCall {
            lastSeen = now
            isOver = false
        }
        guard let seen = lastSeen, now - seen >= Self.patience else { return false }
        lastSeen = nil
        isOver = true
        return true
    }
}

// MARK: - Two questions to macOS

/// Where a running program sits on disk; nil when macOS does not say.
private func programPath(_ pid: pid_t) -> String? {
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let length = Int(proc_pidpath(pid, &buffer, UInt32(buffer.count)))
    guard length > 0 else { return nil }
    return String(decoding: buffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

/// Nil when macOS does not answer, which says nothing about the call.
private func teamsSaysItIsInCall() -> Bool? {
    var answer: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&answer) == kIOReturnSuccess, let held = answer else { return nil }
    // One list of notes for each process; each note is a dictionary with its text under "AssertName".
    let perProcess = (held.takeRetainedValue() as NSDictionary).allValues
    let notes = perProcess.compactMap { $0 as? [[String: Any]] }.joined()
    return TeamsCall.isInCall(notes: notes.compactMap { $0["AssertName"] as? String })
}
#endif
