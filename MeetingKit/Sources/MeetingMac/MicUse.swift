// Two lessons here come from others, both MIT, see THIRD_PARTY.md; the code is our own.
// amanu (`AudioProcesses.swift`): ask who runs input first, and only then for names. Asking every
// silent program for its name every second made macOS's audio service grow without end.
// Anarlog (`crates/detect/src/list/macos.rs`): the end of a Teams call is read from its power note.

import Foundation
import MeetingKit
#if os(macOS)
import CoreAudio
import Darwin
import IOKit.pwr_mgt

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
    private var inputWatches: [AudioObjectID: PropertyWatch] = [:]
    private var watcher = MicWatcher()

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

    // All on `queue`.

    private func listen() {
        inputWatches = [:]
        systemWatches = []   // the old ones go before the new ones come
        systemWatches = [
            PropertyWatch(HAL.system, kAudioHardwarePropertyProcessObjectList, on: queue) { [weak self] in
                self?.soon { $0.look() }
            },
            PropertyWatch(HAL.system, kAudioHardwarePropertyDevices, on: queue) { [weak self] in
                self?.soon {
                    $0.watcher.devicesChanged()
                    $0.look()
                }
            },
            // macOS restarted its audio service: it has forgotten everybody who listened.
            PropertyWatch(HAL.system, kAudioHardwarePropertyServiceRestarted, on: queue) { [weak self] in
                self?.soon {
                    $0.watcher.serviceRestarted()
                    $0.listen()
                    $0.look()
                }
            },
        ]
    }

    /// Not here and now: that could end the watch that is just calling.
    private func soon(_ work: @escaping (MicUse) -> Void) {
        queue.async { [weak self] in if let self { work(self) } }
    }

    private func look() {
        let news = watcher.look(CoreAudioAnswers(), now: ProcessInfo.processInfo.systemUptime)
        inputWatches = inputWatches.filter { watcher.inputs.contains($0.key) }
        for device in watcher.inputs where inputWatches[device] == nil {
            inputWatches[device] = PropertyWatch(device, kAudioDevicePropertyDeviceIsRunningSomewhere, on: queue) {
                [weak self] in self?.soon { $0.look() }
            }
        }
        if let app = news.endedCall { ended.send(app) }
        if let users = news.users { found.send(users) }
    }
}

// MARK: - The questions to macOS

private struct CoreAudioAnswers: MicAnswers {
    func devices() -> [UInt32]? { HAL.list(HAL.system, kAudioHardwarePropertyDevices) }
    func hasInput(_ device: UInt32) -> Bool? {
        HAL.list(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).map { !$0.isEmpty }
    }
    func isRunning(_ device: UInt32) -> Bool { HAL.isOn(device, kAudioDevicePropertyDeviceIsRunningSomewhere) }
    func programs() -> [UInt32]? { HAL.list(HAL.system, kAudioHardwarePropertyProcessObjectList) }
    func isRecording(_ program: UInt32) -> Bool? {
        HAL.read(program, kAudioProcessPropertyIsRunningInput, as: UInt32(0)).map { $0 != 0 }
    }
    func isPlaying(_ program: UInt32) -> Bool { HAL.isOn(program, kAudioProcessPropertyIsRunningOutput) }
    func describe(_ program: UInt32) -> AudioProgram? {
        guard let pid = HAL.read(program, kAudioProcessPropertyPID, as: pid_t(0)) else { return nil }
        return AudioProgram(pid: pid, bundleID: HAL.text(program, kAudioProcessPropertyBundleID),
                            path: programPath(pid), thisApp: (getpid(), Bundle.main.bundleIdentifier),
                            bundleOf: { Bundle(path: $0)?.bundleIdentifier })
    }
    func teamsIsInCall() -> Bool? { teamsSaysItIsInCall() }
}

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

// MARK: - The rules, free of macOS

/// What macOS says about microphones and programs, both known by a number. Nil: it gave no answer.
protocol MicAnswers {
    func devices() -> [UInt32]?
    func hasInput(_ device: UInt32) -> Bool?
    /// Whether any program uses the device.
    func isRunning(_ device: UInt32) -> Bool
    /// The programs that have to do with sound.
    func programs() -> [UInt32]?
    func isRecording(_ program: UInt32) -> Bool?
    func isPlaying(_ program: UInt32) -> Bool
    func describe(_ program: UInt32) -> AudioProgram?
    func teamsIsInCall() -> Bool?
}

/// Works out from macOS's answers who uses the microphone, with as few questions as possible.
struct MicWatcher {
    /// The devices that can record.
    private(set) var inputs = Set<UInt32>()
    /// For 15 s after a change `inputs` is found anew at every look: a headset that is just connecting has no
    /// input for a moment, and macOS does not tell when it gets one.
    private var hasChanged = true
    private var changedAt = 0.0
    /// So many seconds after a restart of macOS's audio service nobody is taken to have let go of the microphone:
    /// the programs come back one by one, and stopping late costs less than stopping early.
    static let comeback = 10.0
    private var hasRestarted = false
    private var allBackAt = 0.0
    private var looks = 0
    /// Who had the microphone at the last look, this app not counted.
    private var recording = Set<UInt32>()
    private var known: [UInt32: AudioProgram] = [:]
    private var last: Set<MicUser>?
    private var teams = TeamsCall()

    mutating func devicesChanged() { hasChanged = true }

    /// The numbers mean something else now.
    mutating func serviceRestarted() {
        inputs = []
        known = [:]
        recording = []
        hasChanged = true
        hasRestarted = true
    }

    /// Every 1.5 s and whenever macOS says that something changed. `users` is nil when there is no news,
    /// `endedCall` an app whose call is over although it keeps the microphone.
    mutating func look(_ mac: some MicAnswers, now: Double) -> (users: Set<MicUser>?, endedCall: String?) {
        looks += 1
        if hasChanged {
            hasChanged = false
            changedAt = now
        }
        if hasRestarted {
            hasRestarted = false
            allBackAt = now + Self.comeback
        }
        // Every half minute too, in case a device came without a word.
        if now - changedAt < 15 || looks % 20 == 0 { findInputs(mac) }
        // No answer: macOS is busy with itself. That is not the end of a call.
        guard var users = readUsers(mac) else { return (nil, nil) }
        if now < allBackAt, let last, !Set(last.map(\.bundleID)).isSubset(of: users.map(\.bundleID)) {
            return (nil, nil)
        }
        var endedCall: String?
        if let user = users.first(where: { TeamsCall.isTeams($0.bundleID) }) {
            // At every look: a call whose note was never seen has no end.
            if let inCall = mac.teamsIsInCall(), teams.hasEnded(inCall: inCall, at: now) {
                endedCall = user.bundleID
            }
            // Taken out until its next call, which would go unnoticed if Teams never seemed to stop.
            if teams.isOver { users = users.filter { !TeamsCall.isTeams($0.bundleID) } }
        } else {
            teams = TeamsCall()   // Teams let go of the microphone by itself
        }
        if users == last { return (nil, endedCall) }
        last = users
        return (users, endedCall)
    }

    private mutating func findInputs(_ mac: some MicAnswers) {
        guard let devices = mac.devices() else { return }
        inputs = Set(devices.filter { mac.hasInput($0) ?? inputs.contains($0) })
    }

    private mutating func readUsers(_ mac: some MicAnswers) -> Set<MicUser>? {
        // The cheap question first. But not in a call: it may just move to a headset that is not in `inputs` yet,
        // so then the programs themselves have to say that they are done.
        guard last?.isEmpty == false || inputs.contains(where: { mac.isRunning($0) }) else { return [] }
        guard let programs = mac.programs() else { return nil }
        // Before any name is looked up: macOS may give the number of a program that has ended to another one.
        let alive = Set(programs)
        known = known.filter { alive.contains($0.key) }
        var now: [UInt32: AudioProgram] = [:]
        for program in programs {
            guard let isOn = mac.isRecording(program) else {
                if recording.contains(program) { return nil }
                continue
            }
            if isOn, let who = describe(program, mac), !who.isThisApp { now[program] = who }
        }
        recording = Set(now.keys)
        if now.isEmpty { return [] }
        let playing = programs.filter { mac.isPlaying($0) }.compactMap { describe($0, mac) }
        return micUsers(recording: Array(now.values), playing: playing)
    }

    /// Asked once and remembered, see the note at the top of this file.
    private mutating func describe(_ program: UInt32, _ mac: some MicAnswers) -> AudioProgram? {
        if let who = known[program] { return who }
        let who = mac.describe(program)
        known[program] = who
        return who
    }
}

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
