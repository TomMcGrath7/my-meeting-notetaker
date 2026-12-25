import Foundation
import MeetingKit
@testable import MeetingMac

/// A Mac whose clock only moves when a test says so. Its microphone and its loudspeaker carry the same tone at the
/// same time, so wherever a recording has both sides, both must hold the same samples.
///
/// It stands in for the devices, not for Core Audio: what SoundDevices.swift does has to be tried on a Mac.
///
/// Safe to share: the waiting work is behind a lock, and for the rest a test does one thing after the other.
final class PretendMac: @unchecked Sendable {
    struct Device {
        /// What it runs at. What it says is the rate it had when it was opened.
        var rate = 16_000.0
        /// Seconds until opening returns, and from then until it delivers.
        var opening = 0.0, waking = 0.0
        var isMissing = false
        /// So many openings bring nothing at all.
        var deadOpenings = 0
        var isSilent = false
        var loudness = 0.5
        var isRawArray = false
    }
    var microphone = Device(), systemSound = Device()
    var othersPlay = true, isProven = false
    private(set) var hasProof = false
    private(set) var time = 1000.0
    /// When each device was opened, in seconds since the start.
    private(set) var opened: [AudioChannel: [Double]] = [:]

    private struct Job {
        var at: Double, number: Int
        var queue: ObjectIdentifier?
        var work: () -> Void
    }
    private let jobs = Locked<[Job]>([])
    private let numbers = Locked(0)
    private var busy = Set<ObjectIdentifier>()
    private var dead = Set<Int>()
    private struct Reader {
        var id: Int
        var changed: (DeviceChange) -> Void
        /// Set when another device was chosen, and this one just goes on.
        var device: Device?
    }
    private var running: [AudioChannel: Reader] = [:]

    var machine: Machine {
        Machine(
            microphone: { [self] _, hear, control, changed in try open(.me, hear, control, changed) },
            systemSound: { [self] _, hear, control, changed in try open(.them, hear, control, changed) },
            mustAskForMicrophone: { [self] in mustAsk },
            askForMicrophone: { [self] in await ask() },
            othersPlay: { [self] in othersPlay }, systemSoundIsProven: { [self] in isProven },
            rememberSystemSound: { [self] in hasProof = true }, now: { [self] in time },
            after: { [self] seconds, queue, work in later(seconds, on: queue, work) })
    }

    // MARK: time

    func later(_ seconds: Double, on queue: DispatchQueue? = nil, _ work: @escaping () -> Void) {
        let number = next()
        let job = Job(at: time + seconds, number: number, queue: queue.map(ObjectIdentifier.init), work: work)
        jobs.use { $0.append(job) }
    }

    /// Lets time go by. While a queue is busy, what is waiting for it has to wait, as on a real one.
    func pass(_ seconds: Double, busy queue: DispatchQueue? = nil) {
        let end = time + seconds, before = busy
        if let queue { busy.insert(ObjectIdentifier(queue)) }
        while let job = due(end) {
            time = max(time, job.at)
            job.work()
        }
        time = max(time, end)
        busy = before
    }

    private func due(_ end: Double) -> Job? {
        jobs.use { jobs in
            let waiting = jobs.indices.filter { index in
                jobs[index].at <= end && jobs[index].queue.map { !busy.contains($0) } ?? true
            }
            let first = waiting.min { (jobs[$0].at, jobs[$0].number) < (jobs[$1].at, jobs[$1].number) }
            return first.map { jobs.remove(at: $0) }
        }
    }

    private func next() -> Int { numbers.use { $0 += 1; return $0 } }

    // MARK: devices

    /// macOS tells that something has changed about the device that is open.
    func tell(_ channel: AudioChannel, _ change: DeviceChange) { running[channel]?.changed(change) }

    /// The owner chooses another one. What is open goes on until it is closed.
    func plugIn(_ microphone: Device) {
        running[.me]?.device = self.microphone
        self.microphone = microphone
        tell(.me, .another)
    }

    /// The device that is open gives nothing any more, without a word.
    func fallSilent(_ channel: AudioChannel) { if let id = running[channel]?.id { dead.insert(id) } }

    private func device(_ channel: AudioChannel) -> Device { channel == .me ? microphone : systemSound }

    private func open(_ channel: AudioChannel, _ hear: @escaping (Sound) -> Void, _ control: DispatchQueue,
                      _ changed: @escaping (DeviceChange) -> Void) throws -> OpenedDevice {
        opened[channel, default: []].append(time - 1000)
        if device(channel).opening > 0 { pass(device(channel).opening, busy: control) }
        let now = device(channel), id = next()
        if now.isMissing { throw FileProblem(sentence: "It is not there.") }
        running[channel] = Reader(id: id, changed: changed)
        if opened[channel, default: []].count > now.deadOpenings {
            deliver(channel, id, saying: now.rate, from: time + now.waking, hear)
        }
        return OpenedDevice(name: "pretend") { [self] in if running[channel]?.id == id { running[channel] = nil } }
    }

    /// Every 10 ms, until it is closed.
    private func deliver(_ channel: AudioChannel, _ id: Int, saying rate: Double, from start: Double,
                         _ hear: @escaping (Sound) -> Void) {
        later(start + 0.01 - time) { [self] in
            guard let reader = running[channel], reader.id == id, !dead.contains(id) else { return }
            let now = reader.device ?? device(channel)
            let samples = (0..<Int(now.rate / 100)).map { frame -> Float in
                now.isSilent ? 0 : Float(now.loudness * tone(start - 1000 + Double(frame) / now.rate))
            }
            hear(Sound(samples: samples, rate: rate, time: start, isRawArray: now.isRawArray))
            deliver(channel, id, saying: rate, from: start + 0.01, hear)
        }
    }

    // MARK: the question about the microphone

    var mustAsk = false
    private let question = Locked<CheckedContinuation<Bool, Never>?>(nil)

    private func ask() async -> Bool {
        if !mustAsk { return true }
        return await withCheckedContinuation { answer in question.use { $0 = answer } }
    }

    /// Waits until the question is there, and answers it.
    func answer(_ yes: Bool) async {
        await until { self.question.use { $0 != nil } }
        let asked = question.use { question in
            defer { question = nil }
            return question
        }
        asked?.resume(returning: yes)
    }

    /// Answers, and waits until the recording has taken note of a yes.
    func sayYes() async {
        let before = numbers.use { $0 }
        await answer(true)
        await until { self.numbers.use { $0 } != before }
    }
}

/// For what another thread is about to do.
func until(_ done: () -> Bool) async {
    for _ in 0..<5000 where !done() { try? await Task.sleep(for: .milliseconds(1)) }
}

/// The tone of all pretend devices.
func tone(_ time: Double) -> Double { sin(2 * .pi * 440 * time) }

/// Collects what one channel hands over and says. It also holds on to the channel: one that nobody holds is gone
/// after its first job, and a test would then watch over nothing.
final class Heard {
    var blocks: [AudioBlock] = []
    var said: [String] = []
    private var captures: [ChannelCapture] = []

    func capture(_ channel: AudioChannel, on mac: PretendMac) -> ChannelCapture {
        let capture = ChannelCapture(channel, mac.machine, origin: 1000,
                                     hear: { [weak self] in self?.blocks.append($0) },
                                     say: { [weak self] in self?.said.append($0) })
        captures.append(capture)
        return capture
    }
}

extension [AudioBlock] {
    /// Where sound is missing between two blocks.
    var gaps: [(from: Double, to: Double)] {
        zip(self, dropFirst()).filter { $1.start - $0.end > 0.001 }.map { ($0.end, $1.start) }
    }

    /// The part of the samples that are not the pretend tone at their time. Next to a gap the filter fades, so a few
    /// are always off.
    func wrong(loudness: Double = 0.5) -> Double {
        var wrong = 0, all = 0
        for block in self {
            for (index, sample) in block.samples.enumerated() {
                let time = block.start + Double(index) / Double(AudioBlock.sampleRate)
                all += 1
                if abs(Double(sample) / 32767 - loudness * tone(time)) > 0.02 { wrong += 1 }
            }
        }
        return Double(wrong) / Double(Swift.max(1, all))
    }
}
