/// The stretches of sound an engine was given and has said nothing about yet. When it fails, these are
/// the holes in the transcript.
struct Unheard {
    private(set) var stretches: [AudioChannel: [ClosedRange<Double>]] = [:]

    mutating func add(_ block: AudioBlock) {
        var all = stretches[block.channel] ?? []
        if let last = all.last, block.start - last.upperBound < 0.05, block.end >= last.lowerBound {
            all[all.count - 1] = last.lowerBound...max(last.upperBound, block.end)
        } else {
            all.append(block.start...block.end)
        }
        stretches[block.channel] = all
    }

    /// The engine has listened to everything of this channel up to `end`.
    mutating func heard(_ channel: AudioChannel, until end: Double) {
        stretches[channel] = stretches[channel]?.compactMap { $0.upperBound <= end ? nil : max($0.lowerBound, end)...$0.upperBound }
    }

    /// Everything that is left, as events, and forgets it. A few hundredths of a second are no hole.
    mutating func takeMissed(_ reason: String) -> [LiveEvent] {
        defer { stretches = [:] }
        return AudioChannel.allCases.flatMap { channel in
            (stretches[channel] ?? []).filter { $0.upperBound - $0.lowerBound > 0.05 }
                .map { .missed(channel: channel, start: $0.lowerBound, end: $0.upperBound, reason: reason) }
        }
    }
}
