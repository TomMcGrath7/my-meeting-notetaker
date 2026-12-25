import Foundation
import MeetingKit
import Testing
@testable import MeetingMac

private func wave(_ hertz: Double, rate: Double, seconds: Double, loudness: Double = 0.5, from: Double = 0) -> [Float] {
    (0..<Int(rate * seconds)).map { Float(loudness * sin(2 * .pi * hertz * (from + Double($0) / rate))) }
}

/// How far samples are from the tone that belongs at `start`, in dB below it. The first and last are faded.
private func distance(_ samples: [Int16], _ hertz: Double, start: Double = 0) -> Double {
    var off = 0.0, all = 0.0
    for (index, sample) in samples.enumerated() where index > 40 && index < samples.count - 40 {
        let want = 0.5 * sin(2 * .pi * hertz * (start + Double(index) / 16_000))
        off += pow(Double(sample) / 32767 - want, 2)
        all += want * want
    }
    return 10 * log10(all / max(off, 1e-20))
}

private func decibels(_ samples: [Float]) -> Double {
    10 * log10(samples.reduce(0) { $0 + Double($1 * $1) } / Double(max(1, samples.count)))
}

@Suite struct ResamplerTests {
    @Test(arguments: [8000.0, 11_025, 16_000, 22_050, 24_000, 44_099, 44_100, 48_000, 48_001, 96_000])
    func aToneKeepsItsPitchLoudnessAndPlace(rate: Double) {
        let input = wave(1000, rate: rate, seconds: 0.5)
        var whole = Resampler(from: rate), cut = Resampler(from: rate)
        let once = whole.add(input) + whole.finish()
        var pieces: [Int16] = []
        for start in stride(from: 0, to: input.count, by: 441) {
            pieces += cut.add(Array(input[start..<min(input.count, start + 441)]))
        }
        #expect(once == pieces + cut.finish())
        #expect(abs(once.count - 8000) <= 1)
        #expect(distance(once, 1000) > 45)
    }

    /// With weights for every place these would take 7 and 139 MB, made anew at every break.
    @Test(arguments: [48_001.0, 999_999]) func anOddRateCostsLittleMemory(rate: Double) {
        #expect(Resampler(from: rate).weights.count < 600_000)
    }

    @Test(arguments: [9000.0, 12_000, 15_000, 20_000])
    func whatIsTooHighDoesNotComeBackAsAFalseTone(hertz: Double) {
        var resampler = Resampler(from: 48_000)
        let out = resampler.add(wave(hertz, rate: 48_000, seconds: 0.3)) + resampler.finish()
        #expect(decibels(out.map { Float($0) / 32767 }) < -49)   // 40 below the tone, which is at -9
    }

    @Test func silenceStaysSilenceAndRubbishIsSurvived() {
        var resampler = Resampler(from: 48_000)
        #expect((resampler.add([Float](repeating: 0, count: 4800)) + resampler.finish()).allSatisfy { $0 == 0 })
        var loud = Resampler(from: 48_000)
        let bang = [Float](repeating: 30, count: 4800), fall = [Float](repeating: -30, count: 4800)
        let out = loud.add(bang + [.infinity, .nan] + fall)
        #expect(out.contains(32767) && out.contains(-32767))
    }

    /// Cut off instead of rounded, everything between -1 and 1 becomes zero, and quiet sound is mostly there.
    @Test func veryQuietSoundIsRoundedNotCutOff() {
        var resampler = Resampler(from: 16_000)
        let out = resampler.add([Float](repeating: 0.7 / 32767, count: 1600)) + resampler.finish()
        #expect(out[100..<1500].allSatisfy { $0 == 1 })
    }
}

@Suite struct MixingTests {
    private func one(_ first: [Float], channels: Int, second: [Float]? = nil) -> [Float] {
        first.withUnsafeBufferPointer { first in
            guard let second else { return mixed(first, channels: channels, second: nil) }
            return second.withUnsafeBufferPointer { mixed(first, channels: channels, second: $0) }
        }
    }

    /// The voice can be on the second input of an interface, and that can come in the same piece or apart.
    @Test func twoChannelsAreMixedAndOfMoreTheFirstIsTaken() {
        #expect(one([0, 0.25, 0, 0.5], channels: 2) == [0.125, 0.25])
        #expect(one([0, 0], channels: 1, second: [0.25, 0.5]) == [0.125, 0.25])
        #expect(one([0.25, 9, 9, 0.5, 9, 9], channels: 3) == [0.25, 0.5])
        #expect(one([.nan, 0.5], channels: 1) == [0, 0.5])
    }
}

@Suite struct TimelineTests {
    private func feed(_ timeline: inout Timeline, from: Double, seconds: Double, rate: Double = 16_000) -> [AudioBlock] {
        stride(from: from, to: from + seconds - 0.001, by: 0.01).flatMap {
            timeline.add(wave(440, rate: rate, seconds: 0.01, from: $0), rate: rate, at: $0, now: $0 + 0.02)
        }
    }

    @Test func soundThatJoinsOnIsOnePiece() {
        var timeline = Timeline(channel: .me)
        let blocks = feed(&timeline, from: 0.3, seconds: 1) + timeline.finish()
        #expect(abs((blocks.first?.start ?? 0) - 0.3) < 1e-4)
        #expect(blocks.gaps.isEmpty && timeline.breaks == 1 && blocks.wrong() < 0.01)
    }

    @Test func aGapShowsAndWhatFollowsIsInItsPlace() {
        var timeline = Timeline(channel: .them)
        let blocks = feed(&timeline, from: 0, seconds: 0.5) + feed(&timeline, from: 5, seconds: 0.5) + timeline.finish()
        #expect(blocks.gaps.count == 1)
        #expect(blocks.gaps.first.map { abs($0.from - 0.5) < 0.001 && abs($0.to - 5) < 0.001 } == true)
        #expect(blocks.wrong() < 0.01)
    }

    @Test func aNewRateLeavesNoGap() {
        var timeline = Timeline(channel: .me)
        let blocks = feed(&timeline, from: 0, seconds: 0.5)
            + feed(&timeline, from: 0.5, seconds: 0.5, rate: 24_000) + timeline.finish()
        #expect(blocks.gaps.isEmpty && blocks.wrong() < 0.01)
        #expect(blocks.last.map { abs($0.end - 1) < 0.001 } == true)
    }

    /// No clock is exact. Two minutes with one that is 0.01 % too fast or too slow.
    @Test(arguments: [100e-6, -100e-6]) func aClockThatDriftsIsFollowed(drift: Double) {
        var timeline = Timeline(channel: .me), worst = 0.0
        for index in 0..<1200 {
            let at = Double(index) / 10 * (1 + drift)
            let blocks = timeline.add([Float](repeating: 0.1, count: 800), rate: 8000, at: at, now: at + 0.12)
            if let last = blocks.last { worst = max(worst, abs(last.end - (at + 0.1))) }
        }
        #expect(worst < Timeline.tolerance + 0.004)   // the filter holds back a little
        #expect(timeline.breaks <= 4)
    }

    @Test func aWrongTimeStampCostsNothing() {
        var timeline = Timeline(channel: .me)
        var blocks = feed(&timeline, from: 0, seconds: 0.5)
        blocks += timeline.add(wave(440, rate: 16_000, seconds: 0.01), rate: 16_000, at: 90_000, now: 0.51)
        blocks += feed(&timeline, from: 0.51, seconds: 0.5)
        #expect(blocks.allSatisfy { $0.start < 1.1 })
        #expect(blocks.last.map { $0.end > 1 } == true)
    }

    @Test func nothingLiesBeforeTheStart() {
        var timeline = Timeline(channel: .me)
        let sound = wave(440, rate: 16_000, seconds: 0.1)
        let blocks = timeline.add(sound, rate: 16_000, at: -0.05, now: 0.05) + timeline.finish()
        #expect(blocks.first?.start == 0)
        #expect(abs(blocks.reduce(0) { $0 + $1.samples.count } - 800) < 3)
    }
}

@Suite struct ChannelCareTests {
    /// What is done at which second, when the channel goes on like this.
    private func look(_ care: inout ChannelCare, _ channel: AudioChannel, seconds: ClosedRange<Int>,
                      othersPlay: Bool = true, isProven: Bool = false,
                      _ pulse: (Double) -> Pulse) -> [Int: [ChannelCare.Step]] {
        var steps: [Int: [ChannelCare.Step]] = [:]
        for second in seconds {
            let now = Double(second)
            let step = care.look(channel, pulse(now), othersPlay: othersPlay, isProven: isProven, now: now)
            if !step.isEmpty { steps[second] = step }
        }
        return steps
    }

    @Test func allIsWell() {
        var care = ChannelCare()
        #expect(look(&care, .me, seconds: 1...100) { Pulse(last: $0, lastSound: $0, breaks: 1) }.isEmpty)
    }

    @Test func aMutedHeadsetIsToldOnceAndTakenBackAndLaterTheNextTime() {
        var care = ChannelCare()
        #expect(look(&care, .me, seconds: 1...65) { Pulse(last: $0) } == [20: [.tellSilence]])
        #expect(look(&care, .me, seconds: 66...68) { Pulse(last: $0, lastSound: $0) } == [66: [.tellSound]])
        #expect(look(&care, .me, seconds: 69...130) { Pulse(last: $0) } == [108: [.tellSilence]])
    }

    @Test func whatNeverDeliversIsOpenedAgainWithLongerAndLongerPauses() {
        var microphone = ChannelCare(), tap = ChannelCare(), quiet = ChannelCare()
        func openings(_ steps: [Int: [ChannelCare.Step]]) -> [Int] {
            steps.filter { $1.contains(.openAgain) }.keys.sorted()
        }
        #expect(openings(look(&microphone, .me, seconds: 1...100) { _ in Pulse() }) == [4, 11, 24, 49, 98])
        #expect(openings(look(&tap, .them, seconds: 1...100) { _ in Pulse() }) == [4, 11, 24, 49, 98])
        #expect(look(&quiet, .them, seconds: 1...100, othersPlay: false) { _ in Pulse() }.isEmpty)
    }

    @Test func anotherDeviceGetsItsOwnPatience() {
        var care = ChannelCare()
        _ = look(&care, .me, seconds: 1...50) { _ in Pulse() }
        care.resetPatience()
        #expect(look(&care, .me, seconds: 51...54) { _ in Pulse() }[54]?.contains(.openAgain) == true)
    }

    @Test func aDeviceThatStopsIsOpenedAgain() {
        var care = ChannelCare()
        #expect(look(&care, .them, seconds: 1...6) { Pulse(last: min(2, $0), lastSound: min(2, $0)) } == [6: [.openAgain]])
    }

    @Test func silenceOfTheOtherSideMattersUntilThePermissionIsProven() {
        var unknown = ChannelCare(), proven = ChannelCare()
        #expect(look(&unknown, .them, seconds: 1...100) { Pulse(last: $0) } == [20: [.tellSilence]])
        #expect(look(&proven, .them, seconds: 1...100, isProven: true) { Pulse(last: $0) }.isEmpty)
    }

    @Test func soundInPiecesIsOpenedAgainOnceAndThenTold() {
        var care = ChannelCare()
        let steps = look(&care, .me, seconds: 1...30) { Pulse(last: $0, lastSound: $0, breaks: Int($0) * 40) }
        #expect(steps == [3: [.openAgain], 6: [.tellPieces]])
    }
}

@Suite struct RawArrayGainTests {
    /// Half a second of a tone and half a second of the room, again and again.
    private func speech(_ level: Double, room: Double, seconds: Int) -> [Float] {
        (0..<seconds * 2).flatMap { half in
            let loudness = pow(10, (half % 2 == 0 ? level : room) / 20) * 2.0.squareRoot()
            return wave(300, rate: 16_000, seconds: 0.5, loudness: loudness)
        }
    }

    /// The least and the most that was measured on real Macs.
    @Test(arguments: [-56.0, -75]) func speechComesOutAsLoudAsItShould(level: Double) {
        var gain = RawArrayGain()
        let out = gain.lift(speech(level, room: level - 20, seconds: 30), rate: 16_000)
        let last = decibels(Array(out[(29 * 16_000)..<(29 * 16_000 + 8000)]))
        #expect(abs(last - Double(RawArrayGain.target)) < 3)
    }

    @Test func silenceDoesNotPumpUpTheRoom() {
        var gain = RawArrayGain()
        _ = gain.lift(wave(300, rate: 16_000, seconds: 20, loudness: 0.000_02), rate: 16_000)
        _ = gain.lift([Float](repeating: 0, count: 160_000), rate: 16_000)
        #expect(gain.gain == RawArrayGain.start)
    }

    /// The remains of a filter, for example. They say nothing about how quiet the room is.
    @Test(arguments: [Float(1e-25), 1e-22, 1e-9]) func nextToNothingDoesNotPumpUpTheRoom(sample: Float) {
        var gain = RawArrayGain()
        let sound = [Float](repeating: sample, count: 320) + wave(300, rate: 16_000, seconds: 1, loudness: 0.000_02)
        for _ in 0..<10 { _ = gain.lift(sound, rate: 16_000) }
        #expect(gain.gain == RawArrayGain.start)
    }

    @Test func nothingIsLouderThanTheLimitAndABangIsForgotten() {
        var gain = RawArrayGain()
        let bang = gain.lift(wave(300, rate: 16_000, seconds: 0.1), rate: 16_000)
        #expect(bang.allSatisfy { abs($0) <= RawArrayGain.ceiling + 0.0001 })
        let after = gain.lift(wave(300, rate: 16_000, seconds: 3, loudness: 0.001), rate: 16_000)
        #expect((after.suffix(1600).max() ?? 0) > 0.05)
    }

    @Test func howTheSoundIsCutUpMakesNoDifference() {
        let sound = speech(-70, room: -90, seconds: 3)
        var whole = RawArrayGain(), cut = RawArrayGain()
        let pieces = stride(from: 0, to: sound.count, by: 441).flatMap {
            cut.lift(Array(sound[$0..<min(sound.count, $0 + 441)]), rate: 16_000)
        }
        #expect(whole.lift(sound, rate: 16_000) == pieces)
    }
}
