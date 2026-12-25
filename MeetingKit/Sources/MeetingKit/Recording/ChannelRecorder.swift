import Foundation

/// Writes the sound of one channel so that its place in the file is always its time in the recording.
/// That keeps both channels in step for hours, whatever happens to the devices in between: what is
/// missing becomes silence, what comes twice is written once.
///
/// Belongs to one recording session.
final class ChannelRecorder {
    /// Clocks of two devices never agree exactly. Below this difference sound is simply added: a cut or
    /// a hole of a few samples in every block would be heard.
    static let tolerance = 0.02
    /// A block may start this much earlier than the file ends (sound that comes twice). More than that
    /// is a clock that was set back, and cutting would throw away sound that is new.
    static let mostOverlap = 2.0
    /// A gap up to this long is always filled; a longer one only when that much time really has passed.
    static let mostGap = 5.0
    /// Longer than this no gap is filled: a Mac that slept through the night is no recording of silence.
    static let longestGap = 4 * 3600.0

    struct Written {
        /// What went into the file, with the time it has there. Nil when all of it was there already.
        var block: AudioBlock?
        /// A sentence for the owner when the times of the sound made no sense.
        var problem: String?
    }

    let channel: AudioChannel
    private let writer: WAVWriter
    /// Added to the time of every block after the clock of the source has jumped, in samples.
    private var shift = 0

    /// Loudness of the last block, 0 to 1.
    private(set) var level = 0.0
    /// The time of the last sound that was more than digital silence. A quiet room is not digital
    /// silence: its noise is never exactly zero.
    private(set) var lastSound = 0.0
    /// The end of the last block that came from outside, in the time of the file.
    var seconds: Double { Double(writer.samples) / Double(AudioBlock.sampleRate) }
    var isEmpty: Bool { writer.samples == 0 }

    init(channel: AudioChannel, url: URL, syncEvery: Double = 5) throws {
        self.channel = channel
        writer = try WAVWriter(url, syncEvery: syncEvery)
    }

    /// `elapsed` is how long the recording really runs, to tell a gap from a broken clock.
    func take(_ block: AudioBlock, elapsed: Double) throws -> Written {
        var out = Written()
        guard !block.samples.isEmpty else { return out }
        let rate = Double(AudioBlock.sampleRate)
        var gap = 0
        // Far outside any recording, a time cannot even be counted in samples.
        let place = block.start.isFinite && abs(block.start) < 1e9 ? Int((block.start * rate).rounded()) : nil
        func fits(_ gap: Int) -> Bool {
            Double(gap) >= -Self.mostOverlap * rate
                && (Double(gap) <= Self.mostGap * rate
                    || (Double(gap) <= Self.longestGap * rate && seconds + Double(gap) / rate <= elapsed + Self.mostGap))
        }
        // After a jump the clock may also come back to its old time: what fits best is right.
        let ways = place.map { place in Set([shift, 0]).map { (shift: $0, gap: place + $0 - writer.samples) } } ?? []
        if let best = ways.filter({ fits($0.gap) }).min(by: { abs($0.gap) < abs($1.gap) }) {
            shift = best.shift
            gap = best.gap
        } else {
            if let place { shift = writer.samples - place }
            out.problem = "The clock of \(channel == .me ? "the microphone" : "the other side's sound") jumped at "
                + "\(clock(seconds)). Nothing was lost, but from there on the two sides may not be exactly in step."
        }

        var samples = block.samples
        if Double(gap) > Self.tolerance * rate {
            try writeSilence(gap)
        } else if Double(gap) < -Self.tolerance * rate {
            samples.removeFirst(min(-gap, samples.count))
        }
        guard !samples.isEmpty else { return out }

        let start = seconds
        try writer.append(samples)
        let hasSound = Self.hasSound(samples)
        level = hasSound ? Self.loudness(samples) : 0
        if hasSound { lastSound = seconds }
        out.block = AudioBlock(channel: channel, start: start, samples: samples)
        return out
    }

    func close() throws { try writer.close() }

    /// After a failed write: lets go of the file and makes its header right by its length.
    func abandon() {
        writer.abandon()
        _ = try? WAVReader.repair(writer.url)
    }

    private func writeSilence(_ count: Int) throws {
        let second = [Int16](repeating: 0, count: AudioBlock.sampleRate)
        var left = count
        while left > 0 {
            try writer.append(left >= second.count ? second : Array(second[..<left]))
            left -= second.count
        }
    }

    static func hasSound(_ samples: [Int16]) -> Bool {
        samples.withUnsafeBufferPointer { p in
            var i = 0
            while i < p.count { if p[i] != 0 { return true }; i += 1 }
            return false
        }
    }

    /// Good enough for a meter: looks at a few hundred samples of a block, not at all of them.
    static func loudness(_ samples: [Int16]) -> Double {
        let step = max(1, samples.count / 400)
        return AudioBlock(channel: .me, start: 0, samples: stride(from: 0, to: samples.count, by: step).map { samples[$0] }).level
    }
}
