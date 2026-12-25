// The rules for placing sound on one clock and for noticing a tap that has gone dead are written after Anarlog's
// `tools/meeting-capture` (`AudioTrack.swift`, `CallAudio.swift`), commit 3756b2a4c7c2dc6d374704cf06a67b8f9d77d8c8;
// `RawArrayGain` after Meeting Transcriber's `MicRawArrayGain.swift`, commit
// 03b7dd5fe81f76790cc6c9df60718df371d350a9. MIT, see MeetingKit/THIRD_PARTY.md.
//
// Nothing here knows of macOS, so its tests run anywhere.

import Foundation
import MeetingKit

// MARK: - Watching over a channel

/// How the sound of a channel is doing since its device was opened. Times are those of `Machine.now`.
struct Pulse: Equatable {
    var last: Double?
    /// The last time it was more than digital silence. A quiet room is not digital silence.
    var lastSound: Double?
    /// How often sound did not join on to what came before, since the start of the recording.
    var breaks = 0
    /// What the device delivers is not what it says, see `DeviceChange.newRate`.
    var isGarbled = false
}

/// What to do about a channel, from how it was doing in the last second. Knows nothing of macOS.
struct ChannelCare: Equatable {
    enum Step: Equatable { case openAgain, tellSilence, tellSound, tellPieces }

    /// Seconds without any delivery after which a channel that should have one is opened again.
    static let stall = 3.0

    /// Seconds in which a newly opened device has delivered nothing although it should, and how many are too many.
    private var missing = 0.0
    private var patienceForFirst = ChannelCare.stall
    private var silence = 0.0
    /// Doubles with every time it was told: some headsets are digitally silent whenever nobody speaks.
    private var patience = 20.0
    private var toldSilence = false
    private var breaks = 0
    private var raggedSeconds = 0
    private var openedForPieces = false
    private var toldPieces = false

    /// Sound has come, or another device was chosen: how long the last one took says nothing about the next.
    mutating func resetPatience() {
        missing = 0
        patienceForFirst = Self.stall
    }

    /// Call once a second. `othersPlay`: another program is playing, so `them` should have sound. `isProven`:
    /// the permission for system sound is there.
    mutating func look(_ channel: AudioChannel, _ pulse: Pulse, othersPlay: Bool, isProven: Bool = false,
                       now: Double) -> [Step] {
        var steps: [Step] = []

        // A microphone always delivers, silence too. A tap does so only while something plays.
        let shouldDeliver = channel == .me || othersPlay
        if let last = pulse.last {
            resetPatience()
            if shouldDeliver, now - last > Self.stall { steps.append(.openAgain) }
        } else if shouldDeliver {
            // A tap may be dead from birth, see `CallSound.start`. But a headset that is slow to wake up only has
            // to start over when it is opened again, and without the permission it is no use: so the pauses double.
            // Counted by looks, not by the clock: there are none while the device is still being opened.
            missing += 1
            if missing > patienceForFirst {
                missing = 0
                patienceForFirst = min(patienceForFirst * 2, 60)
                steps.append(.openAgain)
            }
        } else {
            missing = 0
        }

        // Digital silence, or nothing at all. On the other side it only matters until the permission is proven:
        // from then on it is just a call in which nobody speaks.
        if let sound = pulse.lastSound, now - sound < 2 {
            if toldSilence { steps.append(.tellSound) }
            silence = 0
            toldSilence = false
        } else if channel == .me || (othersPlay && !isProven) {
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

// MARK: - A microphone that is far too quiet

/// Makes a MacBook's own microphone as loud as it normally is, while it delivers raw sound.
///
/// When a program switches on Apple's voice processing, as call apps do, the built-in microphone changes for
/// everybody from one finished channel to three raw ones, 26 to 53 dB quieter. Written with 16 bits that is next to
/// nothing: a real meeting gave no transcript at all. Made louder before that step, it was as good as ever. How
/// much is missing differs from Mac to Mac, so it is measured while somebody speaks.
/// Meeting Transcriber measured all of this, and the figures are its own.
struct RawArrayGain {
    static let start: Float = 36, most: Float = 50
    /// Where speech belongs, and the peak that no sample passes (-3 dB).
    static let target: Float = -28
    static let ceiling: Float = 0.708
    /// Less than one step of 24 bit. No microphone hears that, and squared it can become a plain zero.
    static let nothing: Float = 1e-7

    /// In dB.
    private(set) var gain = RawArrayGain.start
    /// What the limiter leaves of the gain.
    private var limiter: Float = 1

    // The piece of 20 ms that is being measured, the loudness of the pieces of the last 1.5 s, and for how many
    // pieces in a row somebody has been speaking.
    private var rate = 0.0
    private var sum: Float = 0
    private var count = 0
    private var zeros = 0
    private var levels: [Float] = []
    private var speaking = 0

    mutating func lift(_ sound: [Float], rate: Double) -> [Float] {
        if rate != self.rate { self = RawArrayGain(gain: gain, rate: rate) }
        let piece = max(1, Int(rate * 0.02))
        let release = Self.factor(20 / Float(rate))   // the limiter lets go by 20 dB a second
        var factor = Self.factor(gain)
        return sound.map { sample in
            let loud = sample * factor
            limiter = min(1, limiter * release)
            if abs(loud) * limiter > Self.ceiling { limiter = Self.ceiling / abs(loud) }
            sum += sample * sample
            count += 1
            if abs(sample) < Self.nothing { zeros += 1 }
            if count == piece {
                measure()
                factor = Self.factor(gain)
            }
            return loud * limiter
        }
    }

    init(gain: Float = RawArrayGain.start, rate: Double = 0) {
        self.gain = gain
        self.rate = rate
    }

    private mutating func measure() {
        defer { (sum, count, zeros) = (0, 0, 0) }
        // Zeros are a hole in the sound. They would teach a floor that the room does not have.
        guard zeros * 10 <= count else { return speaking = 0 }
        let level = 10 * log10(sum / Float(count))
        levels = levels.suffix(74) + [level]
        // Speech stands out from the quietest moment of the last 1.5 s, for longer than a click. In silence
        // nothing changes, so that pauses do not pump up the noise of the room.
        guard level >= (levels.min() ?? level) + 8 else { return speaking = 0 }
        speaking += 1
        let missing = Self.target - (level + gain)
        guard speaking >= 3, abs(missing) > 2 else { return }
        gain = min(Self.most, max(0, gain + min(0.04, max(-0.04, missing))))   // 2 dB a second
    }

    private static func factor(_ decibels: Float) -> Float { pow(10, decibels / 20) }
}

// MARK: - One clock, one format

/// One channel, as a copy. `first` holds a sample of each of its `channels` in turn; `second` is the other half when a
/// device delivers its two channels apart.
/// Two channels are mixed. Of more, the first is taken: the others may be echo references or empty inputs of
/// an interface, and mixing them in makes the voice quieter or loses it.
func mixed(_ first: UnsafeBufferPointer<Float>, channels: Int, second: UnsafeBufferPointer<Float>?) -> [Float] {
    let frames = min(first.count / channels, second?.count ?? Int.max)
    return (0..<frames).map { frame -> Float in
        var value = first[frame * channels]
        if channels == 2 { value = (value + first[frame * 2 + 1]) / 2 }
        if let second { value = (value + second[frame]) / 2 }
        return value.isFinite ? value : 0
    }
}

/// Puts what a device delivers in its place in the recording, at 16 kHz and 16 bit.
struct Timeline {
    /// No device runs at exactly the rate it says. Up to here samples are placed by counting, so none is
    /// dropped or doubled; beyond it the Mac's clock wins. Anarlog's figure.
    static let tolerance = 0.005

    private let channel: AudioChannel
    private var resampler: Resampler?
    /// One for `rate` that has heard nothing yet: its table is made once, not at every break.
    private var unused: Resampler?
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
            if unused == nil || rate != self.rate { unused = Resampler(from: rate) }
            resampler = unused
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
    /// At most so many places between two input samples have weights of their own. For a place in between, the
    /// weights lie on a straight line from one to the next: at 44,099 Hz there would be 16,000 of them. That error is
    /// smaller than the one of rounding to 16 bit.
    static let mostPlaces = 256

    /// Output sample `n` lies at input sample `n * down / up`.
    private let up: Int
    private let down: Int
    /// How many input samples the filter reaches to each side.
    private let reach: Int
    /// So many places between two input samples have weights: all `up` that occur, when they are not too many.
    private let places: Int
    /// For each of them, and for the next input sample itself: the weights of `2 * reach` samples around it.
    let weights: [Float]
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
        let places = min(up, Self.mostPlaces)
        var weights: [Float] = []
        weights.reserveCapacity((places + 1) * 2 * reach)
        for place in 0...places {
            let row = (0..<2 * reach).map { index -> Double in
                let distance = Double(index - reach + 1) - Double(place) / Double(places)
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
        self.places = places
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
            let sample = next * down / up, place = next * down % up * places
            let first = sample - reach + 1 - heldFrom
            let row = place / up * 2 * reach, after = row + 2 * reach
            let part = Float(place % up) / Float(up)   // 0 when every place has its own weights
            var sum: Float = 0
            for index in 0..<2 * reach {
                let weight = weights[row + index] + part * (weights[after + index] - weights[row + index])
                sum += held[first + index] * weight
            }
            out.append(sum.isNaN ? 0 : Int16((max(-1, min(1, sum)) * 32767).rounded()))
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

