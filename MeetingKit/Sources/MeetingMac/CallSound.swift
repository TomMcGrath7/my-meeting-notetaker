// When a tap that has gone dead is opened again follows Anarlog's `tools/meeting-capture`, commit
// 3756b2a4c7c2dc6d374704cf06a67b8f9d77d8c8. That the microphone goes first was measured by Meeting Transcriber
// (commit 03b7dd5fe81f76790cc6c9df60718df371d350a9, `docs/architecture/recording.md`).
// MIT, see MeetingKit/THIRD_PARTY.md.
//
// Nothing in this file needs a Mac, so its tests run anywhere. The devices are in SoundDevices.swift.

import Foundation
import MeetingKit

/// Records a call on this Mac: the microphone as `me`, everything the Mac plays as `them`.
///
/// - Both channels carry the Mac's own clock, counted from the start of the recording, so they stay in step.
///   That clock stands still while the Mac sleeps.
/// - `them` is everything that is heard, not only the call: music and other apps too, this app excepted.
///   While nothing plays, macOS sends nothing at all, so `them` has no blocks then. That is not a fault.
/// - A headset that is plugged in, a new rate, a restart of macOS's audio service: only the channel it
///   concerns is opened again, by itself and for as long as it takes. The other goes on, and what was lost
///   shows as a jump in `AudioBlock.start`.
/// - Whether system sound may be recorded cannot be asked. Without the permission macOS delivers silence, so
///   silence while another program plays for 20 s is told in `notices`, until sound was heard once.
///
/// One recording at a time. Safe to share between threads: everything that changes is behind a lock.
public final class CallSound: AudioSource, Sendable {
    private struct Recording {
        var id: UUID
        var channels: [ChannelCapture]
        var out: AsyncThrowingStream<AudioBlock, Error>.Continuation
    }
    private struct State {
        var recording: Recording?
        /// Counts the calls of `stop`, so that one that comes while `start` still waits is not lost.
        var stops = 0
    }
    private let machine: Machine
    private let state = Locked(State())
    /// Kept for somebody who starts to listen only after `start`, but not beyond the end of the recording.
    private let said = Broadcast<String>(keeping: 20)

    init(_ machine: Machine) { self.machine = machine }
    deinit { finish(nil) }

    public var notices: AsyncStream<String> { said.listen() }

    /// While macOS asks the owner for the microphone, the other side is recorded already and the microphone
    /// joins in after a yes; with the microphone alone this waits for the answer. Throws only when no channel at
    /// all can be recorded, or `stop` came in between; one refused channel is told in `notices`.
    public func start(channels: Set<AudioChannel>) async throws -> AsyncThrowingStream<AudioBlock, Error> {
        guard !channels.isEmpty, !channels.contains(.mixed) else {
            throw FileProblem(sentence: "The Mac records the microphone and the other side apart, not mixed.")
        }
        let (isFree, stops) = state.use { ($0.recording == nil, $0.stops) }
        guard isFree else { throw FileProblem(sentence: Self.taken) }
        said.forget()
        var wanted = channels
        let joinsLater = channels == [.me, .them] && machine.mustAskForMicrophone()
        if channels.contains(.me), !joinsLater, await !machine.askForMicrophone() {
            wanted.remove(.me)
            if wanted.isEmpty {
                throw FileProblem(sentence: "Your own voice is not recorded. " + Permission.microphone.howToAllow)
            }
            said.send(Self.refused)
        }

        let (stream, out) = AsyncThrowingStream<AudioBlock, Error>.makeStream()
        let origin = machine.now()
        let said = said, machine = machine
        func capture(_ channel: AudioChannel) -> ChannelCapture? {
            guard wanted.contains(channel) else { return nil }
            return ChannelCapture(channel, machine, origin: origin, hear: { out.yield($0) }, say: { said.send($0) })
        }
        let me = capture(.me), them = capture(.them)
        let id = UUID()
        try state.use {
            if $0.stops != stops { throw CancellationError() }
            guard $0.recording == nil else { throw FileProblem(sentence: Self.taken) }
            $0.recording = Recording(id: id, channels: [me, them].compactMap { $0 }, out: out)
        }
        // Also when the one who reads the stream goes away without a word. Not in this call: Swift holds a lock
        // on the cancelled task here, and the sound that `finish` waits for may just want that same lock.
        out.onTermination = { [weak self] reason in
            guard case .cancelled = reason else { return }
            DispatchQueue.global().async { [weak self] in self?.finish(id) }
        }

        if joinsLater {
            // The question can stay open for long, unseen behind a call in full screen.
            them?.begin(after: 0)
            me?.begin(whenAllowed: machine.askForMicrophone, orSay: Self.refused)
        } else if let me {
            // The microphone first: opening it switches a Bluetooth headset from music to call quality, and a
            // tap opened just before that switch often stays dead (Meeting Transcriber measured 9 of 30 times,
            // against 0 of 30 in this order).
            // Not longer than 3 s though: a microphone that hangs must not cost the other side.
            me.begin(after: 0) { them?.begin(after: 0) }
            them?.begin(after: 3)
        } else {
            them?.begin(after: 0)
        }
        return stream
    }

    /// The stream ends at once, the devices are closed right after it. A new recording need not wait for that: macOS
    /// keeps every reader of a device apart, and closing one does not take the device away from the other.
    public func stop() async {
        state.use { $0.stops += 1 }
        finish(nil)
        said.forget()
    }

    private static let taken = "The sound of this Mac is already being recorded."
    /// Not `howToAllow`: starting the app again now would end the recording of the other side.
    private static let refused = "Your own voice is not recorded. After the call, allow it in "
        + "\(Permission.microphone.page) and start the app again."

    /// Ends the recording: this one, or with nil whichever runs.
    private func finish(_ id: UUID?) {
        let ending = state.use { state -> Recording? in
            guard let running = state.recording, id == nil || id == running.id else { return nil }
            state.recording = nil
            return running
        }
        guard let ending else { return }
        ending.channels.forEach { $0.end() }
        ending.out.finish()
        said.forget()
    }
}

// MARK: - What is needed of the Mac

/// The Mac as `CallSound` sees it: two devices, a permission and a clock. A test brings a pretend one, in which
/// an hour takes a moment.
struct Machine: Sendable {
    var microphone: OpenDevice
    var systemSound: OpenDevice
    /// Whether macOS would now put its question about the microphone to the owner.
    var mustAskForMicrophone: @Sendable () -> Bool
    /// False: the microphone may not be recorded.
    var askForMicrophone: @Sendable () async -> Bool
    /// Whether a program other than this one plays something, be it silence.
    var othersPlay: @Sendable () -> Bool
    /// Whether system sound was heard not long ago. Then the permission is there.
    var systemSoundIsProven: @Sendable () -> Bool
    var rememberSystemSound: @Sendable () -> Void
    /// Seconds, on the clock that the devices stamp their sound with.
    var now: @Sendable () -> Double
    /// Does something on a queue, so many seconds from now.
    var after: @Sendable (Double, DispatchQueue, @escaping @Sendable () -> Void) -> Void
}

/// What a device delivers at one time.
struct Sound {
    var samples: [Float]
    var rate: Double
    /// Of the first sample, on the clock of `Machine.now`.
    var time: Double
    /// Raw sound of a MacBook's own microphone, far too quiet: see `RawArrayGain`.
    var isRawArray = false
}

enum DeviceChange {
    /// Another device was chosen, or macOS's audio service has restarted.
    case another
    /// The rate is no longer the one it says, so its sound is of no use until it is opened again.
    case newRate
}

/// Something that delivers sound until it is closed.
struct OpenedDevice {
    let name: String
    let close: () -> Void
}

/// Opens a device. Its sound comes on the first queue; a change that asks for opening it again is told on the
/// second.
typealias OpenDevice = @Sendable (
    _ io: DispatchQueue, _ hear: @escaping (Sound) -> Void,
    _ control: DispatchQueue, _ changed: @escaping (DeviceChange) -> Void
) throws -> OpenedDevice

// MARK: - One channel

/// Keeps one channel coming in: opens its device, watches over it, opens it again when it must.
///
/// Opening and closing run on `control`, where Core Audio may keep us waiting for seconds (it does while
/// macOS asks for the permission). Sound is worked on in `io`, outside Core Audio's own callback. The two never wait
/// for each other, except that closing waits for the last sound. That, and the locks around what both use, is why it
/// is safe to share between threads.
final class ChannelCapture: @unchecked Sendable {
    private let channel: AudioChannel
    private let machine: Machine
    private let origin: Double
    private let hear: (AudioBlock) -> Void
    private let say: (String) -> Void

    private let control: DispatchQueue
    private let io: DispatchQueue
    /// What `io` tells `control`.
    private let pulse = Locked(Pulse())

    // On `io`.
    private var timeline: Timeline
    private var gain = RawArrayGain()
    private var toldRawArray = false
    private var ended = false

    // On `control`.
    private var device: OpenedDevice?
    private var begun = false
    private var stopped = false
    private var waiting = false
    private var failures = 0
    private var care = ChannelCare()
    /// Whether the permission for system sound is known to be there.
    private lazy var isProven = channel == .them && machine.systemSoundIsProven()
    private var isRemembered = false

    /// Used from everywhere.
    private let trouble = Locked(Trouble())

    init(_ channel: AudioChannel, _ machine: Machine, origin: Double,
         hear: @escaping (AudioBlock) -> Void, say: @escaping (String) -> Void) {
        self.channel = channel
        self.machine = machine
        self.origin = origin
        self.hear = hear
        self.say = say
        timeline = Timeline(channel: channel)
        control = DispatchQueue(label: "meetingkit.sound.\(channel.rawValue).control", qos: .userInitiated)
        io = DispatchQueue(label: "meetingkit.sound.\(channel.rawValue)", qos: .userInteractive)
    }

    /// `then` runs after the first attempt, whether it worked or not. Only the first call counts.
    func begin(after seconds: Double, then: @escaping @Sendable () -> Void = {}) {
        machine.after(seconds, control) { [self] in
            guard !begun, !stopped else { return }
            begun = true
            open()
            watch()
            then()
        }
    }

    /// Waits for the owner's answer, without anybody else waiting too.
    func begin(whenAllowed ask: @escaping @Sendable () async -> Bool, orSay refused: String) {
        watchOpening()
        Task { [self] in
            if await ask() {
                begin(after: 0)
            } else {
                trouble.use { $0.attempt = nil }
                tell(refused)
            }
        }
    }

    /// Hands over the last sound at once. The device may take longer to close; nobody waits for that.
    func end() {
        trouble.use { $0.isOver = true }
        io.sync {   // after all sound that is still in line there
            guard !ended else { return }
            ended = true
            timeline.finish().forEach(hear)
        }
        machine.after(0, control) { [self] in
            stopped = true
            device?.close()
            device = nil
        }
    }

    private func open() {
        waiting = false
        guard !stopped else { return }
        device?.close()
        device = nil
        pulse.use { $0 = Pulse(breaks: $0.breaks) }
        watchOpening()
        let openDevice = channel == .me ? machine.microphone : machine.systemSound
        do {
            device = try openDevice(io, { [weak self] in self?.take($0) },
                                    control, { [weak self] in self?.changed($0) })
            failures = 0
            let wasTold = trouble.use { trouble -> Bool in
                defer { trouble.isTold = false }
                trouble.attempt = nil
                return trouble.isTold
            }
            if wasTold { tell("\(name) is recorded now.") }
        } catch {
            failures += 1
            trouble.use { $0.attempt = nil }
            // A headset that is changing over is often not ready at the first try; that is no news.
            if failures == Self.failuresToTell {
                trouble.use { $0.isTold = true }
                tell("\(name) is not recorded. \(error.localizedDescription)")
            }
            openAgain(after: min(Double(failures), 5))
        }
    }

    /// Core Audio can keep us waiting without an answer, and then `control` cannot say so.
    private func watchOpening() {
        let attempt = UUID()
        trouble.use { $0.attempt = attempt }
        machine.after(8, .global()) { [weak self] in
            guard let self else { return }
            let hangs = self.trouble.use { trouble -> Bool in
                guard trouble.attempt == attempt, !trouble.isTold else { return false }
                trouble.isTold = true
                return true
            }
            if hangs {
                self.tell("\(self.name) is not recorded yet: macOS does not answer. "
                    + "It may be asking for your permission.")
            }
        }
    }

    private struct Trouble {
        /// The opening that is under way.
        var attempt: UUID?
        /// The owner knows that this channel is missing.
        var isTold = false
        var isOver = false
    }

    /// Not after the end: it would be taken for news about the next recording.
    private func tell(_ sentence: String) {
        trouble.use { if !$0.isOver { say(sentence) } }
    }

    private static let failuresToTell = 3
    private var name: String { channel == .me ? "Your own voice" : "The other side" }

    /// Told on `control`, also in the middle of `open`.
    private func changed(_ change: DeviceChange) {
        if change == .newRate { pulse.use { $0.isGarbled = true } }
        care.resetPatience()
        // Longer for the tap, so that with a new headset the microphone is first here too; see `CallSound.start`.
        openAgain(after: channel == .me ? 0.3 : 1)
    }

    /// The pause lets a device settle that is just changing, and makes one of several changes in a row.
    private func openAgain(after seconds: Double) {
        guard !stopped, !waiting else { return }
        waiting = true
        machine.after(seconds, control) { [weak self] in self?.open() }
    }

    /// Sound from the device, on `io`.
    private func take(_ sound: Sound) {
        if ended || pulse.use({ $0.isGarbled }) { return }
        let now = machine.now()
        var samples = sound.samples
        if sound.isRawArray {
            samples = gain.lift(samples, rate: sound.rate)
            if !toldRawArray {
                toldRawArray = true
                tell("Another program makes this Mac's own microphone very quiet. Your voice is made louder here, "
                    + "and noise with it. A headset avoids this.")
            }
        }
        let blocks = timeline.add(samples, rate: sound.rate, at: sound.time - origin, now: now - origin)
        pulse.use {
            $0.last = now
            $0.breaks = timeline.breaks
            if sound.samples.contains(where: { $0 != 0 }) { $0.lastSound = now }
        }
        blocks.forEach(hear)
    }

    /// Once a second, for as long as the recording runs.
    private func watch() {
        machine.after(1, control) { [weak self] in
            guard let self, !self.stopped else { return }
            self.lookAfterIt()
            self.watch()
        }
    }

    private func lookAfterIt() {
        guard let device, !waiting else { return }
        let pulse = pulse.use { $0 }
        let now = machine.now()
        // Asked only when the answer matters: it costs a question for every program that uses sound.
        let isQuiet = pulse.lastSound.map { now - $0 > ChannelCare.stall } ?? true
        let othersPlay = channel == .them && isQuiet && machine.othersPlay()
        for step in care.look(channel, pulse, othersPlay: othersPlay, isProven: isProven, now: now) {
            switch step {
            case .openAgain: openAgain(after: 0)
            case .tellSilence: tell(silenceSentence(device.name))
            case .tellSound: tell("\(name) is heard now.")
            case .tellPieces: tell("\(name) comes in with many small gaps (\(device.name)).")
            }
        }
        if channel == .them, !isRemembered, pulse.lastSound != nil {
            isRemembered = true
            isProven = true
            machine.rememberSystemSound()
        }
    }

    private func silenceSentence(_ device: String) -> String {
        if channel == .them {
            // Only a guess: the others may just be silent. So no advice that would end the recording.
            return "Nothing is heard from the other side, although a program is playing. If somebody is speaking, "
                + "this app may not be allowed to hear it: look in \(Permission.systemSound.page)."
        }
        return "The microphone (\(device)) gives nothing but silence. If you are speaking, it may be muted on "
            + "the headset, or another one should be chosen in System Settings > Sound > Input."
    }
}
