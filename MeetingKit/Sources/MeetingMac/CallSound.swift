#if os(macOS)
// The tap and its private device are written after Anarlog's `tools/meeting-capture` (`CallAudio.swift`),
// commit 3756b2a4c7c2dc6d374704cf06a67b8f9d77d8c8, and so are the rules for placing sound on one clock
// (`AudioTrack.swift`) and for noticing a tap that has gone dead. That the microphone goes first was measured
// by Meeting Transcriber (commit 03b7dd5fe81f76790cc6c9df60718df371d350a9, `docs/architecture/recording.md`).
// MIT, Copyright (c) 2023-present Fastrepl, Inc. The full notice is in MeetingKit/THIRD_PARTY.md.

import AVFoundation
import CoreAudio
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
/// - Whether system sound may be recorded cannot be asked. Without the permission macOS delivers silence,
///   so silence while another program plays for 20 s is told in `notices`.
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
    private let state = Locked(State())
    /// Kept for somebody who starts to listen only after `start`, but not beyond the end of the recording.
    private let said = Broadcast<String>(keeping: 20)

    public init() {}
    deinit { finish(nil) }

    public var notices: AsyncStream<String> { said.listen() }

    /// Waits for the owner's answer when macOS asks for the microphone. Throws only when no channel at all
    /// can be recorded, or `stop` came in between; one refused channel is told in `notices`.
    public func start(channels: Set<AudioChannel>) async throws -> AsyncThrowingStream<AudioBlock, Error> {
        guard !channels.isEmpty, !channels.contains(.mixed) else {
            throw FileProblem(sentence: "The Mac records the microphone and the other side apart, not mixed.")
        }
        let (isFree, stops) = state.use { ($0.recording == nil, $0.stops) }
        guard isFree else { throw FileProblem(sentence: Self.taken) }
        said.forget()
        var wanted = channels
        if channels.contains(.me), await Permission.microphone.request() != .granted {
            wanted.remove(.me)
            let refused = "Your own voice is not recorded. " + Permission.microphone.howToAllow
            if wanted.isEmpty { throw FileProblem(sentence: refused) }
            said.send(refused)
        }

        let (stream, out) = AsyncThrowingStream<AudioBlock, Error>.makeStream()
        let origin = hostNow()
        let said = said
        let captures = [AudioChannel.me, .them].filter { wanted.contains($0) }.map { channel in
            ChannelCapture(channel, origin: origin, open: channel == .me ? openMicrophone : openSystemSound,
                           hear: { out.yield($0) }, say: { said.send($0) })
        }
        let id = UUID()
        try state.use {
            if $0.stops != stops { throw CancellationError() }
            guard $0.recording == nil else { throw FileProblem(sentence: Self.taken) }
            $0.recording = Recording(id: id, channels: captures, out: out)
        }
        // Also when the one who reads the stream goes away without a word. Not in this call: Swift holds a lock
        // on the cancelled task here, and the sound that `finish` waits for may just want that same lock.
        out.onTermination = { [weak self] reason in
            guard case .cancelled = reason else { return }
            DispatchQueue.global().async { [weak self] in self?.finish(id) }
        }

        // The microphone first: opening it switches a Bluetooth headset from music to call quality, and a
        // tap opened just before that switch often stays dead (Meeting Transcriber measured 9 of 30 times,
        // against 0 of 30 in this order).
        // Not longer than 3 s though: a microphone that hangs must not cost the other side.
        let other = captures.dropFirst().first
        captures.first?.begin(after: 0) { other?.begin(after: 0) {} }
        other?.begin(after: 3) {}
        return stream
    }

    public func stop() async {
        state.use { $0.stops += 1 }
        finish(nil)
        said.forget()
    }

    private static let taken = "The sound of this Mac is already being recorded."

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

/// Seconds on the clock that Core Audio stamps its sound with.
func hostNow() -> Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }

// MARK: - One channel

/// Keeps one channel coming in: opens its device, watches over it, opens it again when it must.
///
/// Opening and closing run on `control`, where Core Audio may keep us waiting for seconds (it does while
/// macOS asks for the permission). Sound arrives on `io`, and `timeline` and `ended` are only touched there.
/// The two never wait for each other, except that closing waits for the last sound. That is why it is safe
/// to share between threads.
private final class ChannelCapture: @unchecked Sendable {
    private let channel: AudioChannel
    private let origin: Double
    private let openDevice: OpenDevice
    private let hear: (AudioBlock) -> Void
    private let say: (String) -> Void

    private let control: DispatchQueue
    private let io: DispatchQueue
    /// What `io` tells `control`.
    private let pulse = Locked(Pulse())

    // On `io`.
    private var timeline: Timeline
    private var ended = false

    // On `control`.
    private var device: OpenedDevice?
    private var begun = false
    private var stopped = false
    private var waiting = false
    private var failures = 0
    /// Also asked by the clock that watches over an opening that hangs.
    private let trouble = Locked(Trouble())
    private var care = ChannelCare()
    private var provenPermission = false
    private var timer: DispatchSourceTimer?

    init(_ channel: AudioChannel, origin: Double, open: @escaping OpenDevice,
         hear: @escaping (AudioBlock) -> Void, say: @escaping (String) -> Void) {
        self.channel = channel
        self.origin = origin
        openDevice = open
        self.hear = hear
        self.say = say
        timeline = Timeline(channel: channel)
        control = DispatchQueue(label: "meetingkit.sound.\(channel.rawValue).control", qos: .userInitiated)
        io = DispatchQueue(label: "meetingkit.sound.\(channel.rawValue)", qos: .userInteractive)
    }

    /// `then` runs after the first attempt, whether it worked or not. Only the first call counts.
    func begin(after seconds: Double, then: @escaping @Sendable () -> Void) {
        control.asyncAfter(deadline: .now() + seconds) { [self] in
            guard !begun, !stopped else { return }
            begun = true
            open()
            let timer = DispatchSource.makeTimerSource(queue: control)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.lookAfterIt() }
            timer.resume()
            self.timer = timer
            then()
        }
    }

    /// Hands over the last sound at once. The device may take longer to close; nobody waits for that.
    func end() {
        io.sync {
            guard !ended else { return }
            ended = true
            timeline.finish().forEach(hear)
        }
        trouble.use { $0.attempt = nil }
        control.async { [self] in
            stopped = true
            timer?.cancel()
            device?.close()
            device = nil
        }
    }

    private func open() {
        waiting = false
        guard !stopped else { return }
        device?.close()
        device = nil
        pulse.use { $0 = Pulse(opened: hostNow(), breaks: $0.breaks) }
        watchOpening()
        // Longer for the tap, so that with a new headset the microphone is first here too; see `start`.
        let pause = channel == .me ? 0.3 : 1
        do {
            device = try openDevice(io, { [weak self] sound, rate, time in
                self?.take(sound, rate: rate, at: time)
            }, control, { [weak self] in self?.openAgain(after: pause) })
            failures = 0
            let wasTold = trouble.use { trouble -> Bool in
                defer { trouble = Trouble() }
                return trouble.isTold
            }
            if wasTold { say("\(name) is recorded now.") }
        } catch {
            failures += 1
            trouble.use { $0.attempt = nil }
            // A headset that is changing over is often not ready at the first try; that is no news.
            if failures == Self.failuresToTell {
                trouble.use { $0.isTold = true }
                say("\(name) is not recorded. \(error.localizedDescription)")
            }
            openAgain(after: min(Double(failures), 5))
        }
    }

    /// Core Audio can keep us waiting without an answer, and then `control` cannot say so.
    private func watchOpening() {
        let attempt = UUID()
        trouble.use { $0.attempt = attempt }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self else { return }
            let hangs = self.trouble.use { trouble -> Bool in
                guard trouble.attempt == attempt, !trouble.isTold else { return false }
                trouble.isTold = true
                return true
            }
            if hangs {
                self.say("\(self.name) is not recorded yet: macOS does not answer. It may be asking for your permission.")
            }
        }
    }

    private struct Trouble {
        /// The opening that is under way.
        var attempt: UUID?
        /// The owner knows that this channel is missing.
        var isTold = false
    }

    private static let failuresToTell = 3
    private var name: String { channel == .me ? "Your own voice" : "The other side" }

    /// The pause lets a device settle that is just changing, and makes one of several changes in a row.
    private func openAgain(after seconds: Double) {
        guard !stopped, !waiting else { return }
        waiting = true
        control.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.open() }
    }

    /// Sound from the device, on `io`.
    private func take(_ sound: [Float], rate: Double, at time: Double) {
        if ended { return }
        let now = hostNow()
        let blocks = timeline.add(sound, rate: rate, at: time - origin, now: now - origin)
        pulse.use {
            $0.last = now
            $0.breaks = timeline.breaks
            if sound.contains(where: { $0 != 0 }) { $0.lastSound = now }
        }
        blocks.forEach(hear)
    }

    /// Once a second.
    private func lookAfterIt() {
        guard let device, !waiting else { return }
        let pulse = pulse.use { $0 }
        // Asked only when the answer matters: it costs a question for every program that uses sound.
        let isQuiet = hostNow() - (pulse.lastSound ?? pulse.opened) > ChannelCare.stall
        let othersPlay = channel == .them && isQuiet && othersArePlaying()
        for step in care.look(channel, pulse, othersPlay: othersPlay, now: hostNow()) {
            switch step {
            case .openAgain: openAgain(after: 0)
            case .tellSilence: say(silenceSentence(device.name))
            case .tellSound: say("\(name) is heard now.")
            case .tellPieces: say("\(name) comes in with many small gaps (\(device.name)).")
            }
        }
        if channel == .them, !provenPermission, pulse.lastSound != nil {
            provenPermission = true
            Permission.rememberSystemSound()
        }
    }

    private func silenceSentence(_ device: String) -> String {
        if channel == .them {
            return "Nothing is heard from the other side, although a program is playing. "
                + Permission.systemSound.howToAllow
        }
        return "The microphone (\(device)) gives nothing but silence. If you are speaking, it may be muted on "
            + "the headset, or another one should be chosen in System Settings > Sound > Input."
    }
}

/// How the sound of a channel is doing. Times are those of `hostNow()`.
struct Pulse: Equatable {
    var opened = 0.0
    var last: Double?
    /// The last time it was more than digital silence. A quiet room is not digital silence.
    var lastSound: Double?
    /// How often sound did not join on to what came before, since the start of the recording.
    var breaks = 0
}

/// What to do about a channel, from how it was doing in the last second. Knows nothing of macOS.
struct ChannelCare: Equatable {
    enum Step: Equatable { case openAgain, tellSilence, tellSound, tellPieces }

    /// Seconds without any delivery after which a channel that should have one is opened again.
    static let stall = 3.0

    /// Seconds that others played while a newly opened tap delivered nothing, and how many are too many.
    private var missing = 0.0
    private var patienceForTap = ChannelCare.stall
    private var everHeard = false
    private var silence = 0.0
    /// Doubles with every time it was told: some headsets are digitally silent whenever nobody speaks.
    private var patience = 20.0
    private var toldSilence = false
    private var breaks = 0
    private var raggedSeconds = 0
    private var openedForPieces = false
    private var toldPieces = false

    /// Call once a second. `othersPlay`: another program is playing, so `them` should have sound.
    mutating func look(_ channel: AudioChannel, _ pulse: Pulse, othersPlay: Bool, now: Double) -> [Step] {
        var steps: [Step] = []

        // A microphone always delivers, silence too. A tap does so only while something plays.
        let since = now - (pulse.last ?? pulse.opened)
        if since > Self.stall, channel == .me || (othersPlay && pulse.last != nil) { steps.append(.openAgain) }

        // A tap that delivered nothing since it was opened may be dead from birth, see `CallSound.start`. Or
        // the permission is missing, and then opening it again is no use: so the pauses double.
        if channel == .them, othersPlay, pulse.last == nil {
            missing += 1
            if missing > patienceForTap {
                missing = 0
                patienceForTap = min(patienceForTap * 2, 60)
                steps.append(.openAgain)
            }
        } else {
            missing = 0
            if pulse.last != nil { patienceForTap = Self.stall }
        }

        // Digital silence, or nothing at all. On the other side it matters until something was heard once:
        // then the permission is there, and silence is just a call in which nobody speaks.
        if let sound = pulse.lastSound, now - sound < 2 {
            if toldSilence { steps.append(.tellSound) }
            everHeard = true
            silence = 0
            toldSilence = false
        } else if channel == .me || (othersPlay && !everHeard) {
            silence += 1
            if silence >= patience, !toldSilence {
                toldSilence = true
                patience *= 2
                steps.append(.tellSilence)
            }
        }

        // Sound that never joins on to what came before: the device runs at another rate than it says.
        // Opening it again asks for the rate afresh. If that does not help, the owner should know.
        raggedSeconds = pulse.breaks - breaks >= 5 ? raggedSeconds + 1 : 0
        breaks = pulse.breaks
        if raggedSeconds == 3 {
            raggedSeconds = 0
            if !openedForPieces {
                openedForPieces = true
                steps.append(.openAgain)
            } else if !toldPieces {
                toldPieces = true
                steps.append(.tellPieces)
            }
        }
        return steps
    }
}

// MARK: - One clock, one format

/// Puts what a device delivers in its place in the recording, at 16 kHz and 16 bit.
struct Timeline {
    /// No device runs at exactly the rate it says. Up to here samples are placed by counting, so none is
    /// dropped or doubled; beyond it the Mac's clock wins. Anarlog's figure.
    static let tolerance = 0.005

    private let channel: AudioChannel
    private var resampler: Resampler?
    private var rate = 0.0
    /// Where the next sound should join on.
    private var expected = 0.0
    /// In samples of the recording: where the next output goes, and up to where something was handed out.
    private var position = 0
    private var handedOut = 0
    /// How often sound did not join on to what came before.
    private(set) var breaks = 0

    init(channel: AudioChannel) { self.channel = channel }

    /// `time` is that of the first sample and `now` that of its arrival, both since the start of the recording.
    mutating func add(_ sound: [Float], rate: Double, at time: Double, now: Double) -> [AudioBlock] {
        guard !sound.isEmpty, rate >= 1000, rate <= 1_000_000 else { return [] }
        let length = Double(sound.count) / rate
        // Sound cannot be from the future or from long ago. One wrong stamp would throw away what follows it.
        let time = time > now - 5 - length && time < now + 1 ? time : now - length
        var blocks: [AudioBlock] = []
        if resampler == nil || rate != self.rate || abs(time - expected) > Self.tolerance {
            blocks = finish()
            breaks += 1
            resampler = Resampler(from: rate)
            self.rate = rate
            expected = time
            position = Int((time * Double(AudioBlock.sampleRate)).rounded())
        }
        expected += length
        blocks += place(resampler?.add(sound) ?? [])
        return blocks
    }

    /// Hands out what the resampler still holds. The next sound starts afresh.
    mutating func finish() -> [AudioBlock] {
        let rest = resampler?.finish() ?? []
        resampler = nil
        return place(rest)
    }

    /// What lies before the start, or before what was handed out already, is cut off.
    private mutating func place(_ samples: [Int16]) -> [AudioBlock] {
        let start = max(position, handedOut)
        let fresh = Array(samples.dropFirst(start - position))
        position += samples.count
        if fresh.isEmpty { return [] }
        handedOut = position
        return [AudioBlock(channel: channel, start: Double(start) / Double(AudioBlock.sampleRate), samples: fresh)]
    }
}

/// Turns sound of any rate into 16 kHz, 16 bit. Everything above 8 kHz is filtered out first, which would
/// otherwise come back as a false tone in the speech; filter and interpolation are one step, a windowed
/// sinc. The output is not later than the input.
struct Resampler {
    /// Output sample `n` lies at input sample `n * down / up`.
    private let up: Int
    private let down: Int
    /// How many input samples the filter reaches to each side.
    private let reach: Int
    /// For each of the `up` places between two input samples: the weights of `2 * reach` samples around it.
    private let weights: [Float]
    /// Input that is still needed, and the number of its first sample. Silence stands before the start.
    private var held: [Float]
    private var heldFrom: Int
    private var next = 0

    init(from rate: Double) {
        let input = Int(rate.rounded()), output = AudioBlock.sampleRate
        var (a, b) = (input, output)
        while b != 0 { (a, b) = (b, a % b) }
        let up = output / a
        // Of the lower of the two rates, 92 % of what it can carry: the filter needs room to fall off.
        let cutoff = 0.92 * min(1, Double(output) / Double(input))
        let reach = Int((16 / cutoff).rounded(.up))
        var weights: [Float] = []
        weights.reserveCapacity(up * 2 * reach)
        for place in 0..<up {
            let row = (0..<2 * reach).map { index -> Double in
                let distance = Double(index - reach + 1) - Double(place) / Double(up)
                let x = Double.pi * distance * cutoff
                let window = 0.5 + 0.5 * cos(Double.pi * distance / Double(reach))
                return (x == 0 ? 1 : sin(x) / x) * window
            }
            let sum = row.reduce(0, +)   // so that every place is equally loud
            weights += row.map { Float($0 / sum) }
        }
        self.up = up
        down = input / a
        self.reach = reach
        self.weights = weights
        held = [Float](repeating: 0, count: reach)
        heldFrom = -reach
    }

    mutating func add(_ sound: [Float]) -> [Int16] {
        held += sound
        return run(until: heldFrom + held.count - reach)
    }

    /// The last bit, with silence after it.
    mutating func finish() -> [Int16] {
        let end = heldFrom + held.count
        held += [Float](repeating: 0, count: reach)
        return run(until: end)
    }

    /// Every output sample that lies before input sample `end`.
    private mutating func run(until end: Int) -> [Int16] {
        var out: [Int16] = []
        while next * down / up < end {
            let sample = next * down / up, place = next * down % up
            let first = sample - reach + 1 - heldFrom, row = place * 2 * reach
            var sum: Float = 0
            for index in 0..<2 * reach { sum += held[first + index] * weights[row + index] }
            out.append(sum.isNaN ? 0 : Int16(max(-1, min(1, sum)) * 32767))
            next += 1
        }
        let done = min(held.count, next * down / up - reach + 1 - heldFrom)
        if done > 0 {
            held.removeFirst(done)
            heldFrom += done
        }
        return out
    }
}

// MARK: - The two devices

/// Something that delivers sound until it is closed.
private struct OpenedDevice {
    let name: String
    let close: () -> Void
}

/// Opens a device. Its sound comes on the first queue (samples of one channel, their rate, the time of the
/// first one); a change that asks for opening it again is told on the second.
private typealias OpenDevice = (
    _ io: DispatchQueue, _ hear: @escaping ([Float], Double, Double) -> Void,
    _ control: DispatchQueue, _ changed: @escaping () -> Void
) throws -> OpenedDevice

/// The microphone that is chosen in System Settings. It is read as it is, without Apple's voice processing,
/// which makes everything else on the Mac quieter; the echo of the other side is dealt with in the core.
private func openMicrophone(io: DispatchQueue, hear: @escaping ([Float], Double, Double) -> Void,
                            control: DispatchQueue, changed: @escaping () -> Void) throws -> OpenedDevice {
    func chosen() -> AudioObjectID? {
        HAL.read(HAL.system, kAudioHardwarePropertyDefaultInputDevice, as: AudioObjectID(0))
    }
    guard let device = chosen(), device != kAudioObjectUnknown else {
        throw FileProblem(sentence: "This Mac has no microphone. Connect one or a headset.")
    }
    let name = HAL.text(device, kAudioObjectPropertyName) ?? "unknown"
    // A headset that is just leaving can still be the chosen one; asking it for sound may hang.
    guard HAL.isOn(device, kAudioDevicePropertyDeviceIsAlive), HAL.hasInput(device),
          let now = HAL.read(device, kAudioDevicePropertyNominalSampleRate, as: Float64(0)), now > 0 else {
        throw FileProblem(sentence: "The microphone (\(name)) is not ready.")
    }
    let rate = Locked(now)
    let close = try openReader(device, "The microphone (\(name)) could not be opened", io: io) { sound, time in
        hear(sound, rate.use { $0 }, time)
    }
    let watches = [
        PropertyWatch(HAL.system, kAudioHardwarePropertyDefaultInputDevice, on: control) {
            if chosen() != device { changed() }
        },
        PropertyWatch(HAL.system, kAudioHardwarePropertyServiceRestarted, on: control, changed: changed),
        // A Bluetooth headset changes its rate when its microphone is opened, and back when it is closed.
        // Opening it again for that would go round in circles, so only the number is taken over.
        PropertyWatch(device, kAudioDevicePropertyNominalSampleRate, on: control) {
            if let new = HAL.read(device, kAudioDevicePropertyNominalSampleRate, as: Float64(0)), new > 0 {
                rate.use { $0 = new }
            }
        },
    ]
    if chosen() != device { changed() }   // it changed while we were not watching yet
    return OpenedDevice(name: name) { withExtendedLifetime(watches) { close() } }
}

/// Everything the Mac plays, except this app.
private func openSystemSound(io: DispatchQueue, hear: @escaping ([Float], Double, Double) -> Void,
                             control: DispatchQueue, changed: @escaping () -> Void) throws -> OpenedDevice {
    try openTap(leavingOut: HAL.thisApp().map { [$0] } ?? [], io: io, hear: hear, control: control, changed: changed)
}

/// A tap on the sound that programs play, inside a private device of its own. That device holds only the tap
/// and no loudspeaker, so nothing is pulled out from under it when the owner changes to a headset.
private func openTap(leavingOut programs: [AudioObjectID], io: DispatchQueue,
                     hear: @escaping ([Float], Double, Double) -> Void,
                     control: DispatchQueue, changed: @escaping () -> Void) throws -> OpenedDevice {
    func loudspeaker() -> AudioObjectID? {
        HAL.read(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, as: AudioObjectID(0))
    }
    let output = loudspeaker()
    let failed = "The Mac's sound could not be tapped"
    let id = UUID()
    let wish = CATapDescription(monoGlobalTapButExcludeProcesses: programs)
    wish.uuid = id
    wish.name = "Meeting notes"
    wish.isPrivate = true
    wish.muteBehavior = CATapMuteBehavior.unmuted
    var tap = AudioObjectID(kAudioObjectUnknown)
    try check(AudioHardwareCreateProcessTap(wish, &tap), failed)
    let madeTap = tap
    var device = AudioObjectID(kAudioObjectUnknown)
    do {
        guard let format = HAL.read(madeTap, kAudioTapPropertyFormat, as: AudioStreamBasicDescription()),
              isPlainFloat(format) else {
            throw FileProblem(sentence: "The Mac's sound comes in a format this app does not know.")
        }
        let parts: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Meeting notes",
            kAudioAggregateDeviceUIDKey: "meetingkit.\(id.uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: id.uuidString, kAudioSubTapDriftCompensationKey: true]
            ],
        ]
        try check(AudioHardwareCreateAggregateDevice(parts as CFDictionary, &device), failed)
        let madeDevice = device
        let close = try openReader(madeDevice, failed, io: io) { hear($0, format.mSampleRate, $1) }
        let watches = [
            PropertyWatch(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, on: control) {
                if loudspeaker() != output { changed() }
            },
            PropertyWatch(HAL.system, kAudioHardwarePropertyServiceRestarted, on: control, changed: changed),
            PropertyWatch(madeTap, kAudioTapPropertyFormat, on: control) {
                let new = HAL.read(madeTap, kAudioTapPropertyFormat, as: AudioStreamBasicDescription())
                if new?.mSampleRate != format.mSampleRate { changed() }
            },
        ]
        if loudspeaker() != output { changed() }   // it changed while we were not watching yet
        return OpenedDevice(name: "the Mac's sound") {
            withExtendedLifetime(watches) { close() }
            _ = AudioHardwareDestroyAggregateDevice(madeDevice)
            _ = AudioHardwareDestroyProcessTap(madeTap)
        }
    } catch {
        if device != kAudioObjectUnknown { _ = AudioHardwareDestroyAggregateDevice(device) }
        _ = AudioHardwareDestroyProcessTap(madeTap)
        throw error
    }
}

/// Lets a device deliver to `io` and returns what ends that. After it nothing more arrives.
private func openReader(_ device: AudioObjectID, _ failed: String, io: DispatchQueue,
                        hear: @escaping ([Float], Double) -> Void) throws -> () -> Void {
    var made: AudioDeviceIOProcID?
    try check(AudioDeviceCreateIOProcIDWithBlock(&made, device, io) { _, sound, time, _, _ in
        let stamp = time.pointee
        guard stamp.mFlags.contains(.hostTimeValid) else { return }
        let samples = oneChannel(sound)
        if !samples.isEmpty { hear(samples, AVAudioTime.seconds(forHostTime: stamp.mHostTime)) }
    }, failed)
    guard let reader = made else { throw FileProblem(sentence: "\(failed).") }
    do { try check(AudioDeviceStart(device, reader), failed) } catch {
        _ = AudioDeviceDestroyIOProcID(device, reader)
        throw error
    }
    return {
        _ = AudioDeviceStop(device, reader)
        _ = AudioDeviceDestroyIOProcID(device, reader)
        io.sync {}   // a last delivery may still be on its way
    }
}

private func isPlainFloat(_ format: AudioStreamBasicDescription) -> Bool {
    format.mFormatID == kAudioFormatLinearPCM && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        && format.mBitsPerChannel == 32 && format.mSampleRate > 0
}

/// One channel out of what a device delivers, as a copy: the memory belongs to Core Audio.
/// Two channels are mixed. Of more, the first is taken: the others may be echo references or empty inputs of
/// an interface, and mixing them in makes the voice quieter or loses it.
func oneChannel(_ list: UnsafePointer<AudioBufferList>) -> [Float] {
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
    guard let buffer = buffers.first(where: { $0.mData != nil && $0.mDataByteSize > 0 }),
          let data = buffer.mData else { return [] }
    let channels = max(1, Int(buffer.mNumberChannels))
    let frames = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size / channels
    let samples = data.assumingMemoryBound(to: Float.self)
    return (0..<frames).map { frame in
        let first = samples[frame * channels]
        let value = channels == 2 ? (first + samples[frame * 2 + 1]) / 2 : first
        return value.isFinite ? value : 0
    }
}

/// Whether a program other than this one plays something, be it silence.
private func othersArePlaying() -> Bool {
    let own = HAL.thisApp()
    return (HAL.list(HAL.system, kAudioHardwarePropertyProcessObjectList) ?? []).contains {
        $0 != own && HAL.isOn($0, kAudioProcessPropertyIsRunningOutput)
    }
}

// MARK: - Trying out the permission

/// The only way to learn whether system sound may be recorded: play a short sound and listen for it. Doing so
/// for the first time also makes macOS ask. May take seconds, so never on the main thread.
/// Nil when it could not be tried.
func systemSoundIsHeard() -> Bool? {
    let heard = Locked(false)
    let io = DispatchQueue(label: "meetingkit.sound.test")
    let control = DispatchQueue(label: "meetingkit.sound.test.control")
    guard let tap = try? openTap(leavingOut: [], io: io, hear: { sound, _, _ in
        if sound.contains(where: { $0 != 0 }) { heard.use { $0 = true } }
    }, control: control, changed: {}) else { return nil }
    defer { tap.close() }
    let tick = URL(fileURLWithPath: "/System/Library/Sounds/Tink.aiff")
    guard let player = try? AVAudioPlayer(contentsOf: tick), player.play() else { return nil }
    return withExtendedLifetime(player) {
        for _ in 0..<30 {
            if heard.use({ $0 }) { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }
}
#endif
