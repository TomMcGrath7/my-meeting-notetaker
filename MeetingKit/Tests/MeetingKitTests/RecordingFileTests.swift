import Foundation
import Testing
@testable import MeetingKit

@Suite struct RecordingFileTests {
    @Test func whatIsWrittenIsRead() throws {
        let t = try TempFolder(), url = t.file("a.wav")
        let w = try WAVWriter(url)
        let sound = (0..<40_000).map { Int16(truncatingIfNeeded: $0 * 7) }
        try w.append(Array(sound[..<30_001]))
        try w.append(Array(sound[30_001...]))
        try w.close()
        let r = try WAVReader(url)
        #expect(r.rate == 16_000 && r.samples == 40_000)
        #expect(try r.read() == sound)
        #expect(try r.read(from: 39_990, count: 100) == Array(sound[39_990...]))
        #expect(try Data(contentsOf: url).count == 44 + 80_000)
    }

    /// A copy of the file at any moment is what is left when the app dies at that moment.
    @Test func afterACrashAtAnyMomentTheFilePlaysToTheLastSecond() throws {
        let t = try TempFolder(), url = t.file("a.wav"), copy = t.file("copy.wav")
        let w = try WAVWriter(url)
        for i in 1...100 {
            try w.append([Int16](repeating: 5, count: 1600))
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: url, to: copy)
            #expect(try WAVReader(copy).seconds > Double(i) / 10 - 1.01)
            #expect(try WAVReader.repair(copy) == i * 1600)
            #expect(try WAVReader(copy).samples == i * 1600)
        }
    }

    @Test func aRecordingNeverWritesOverAnother() throws {
        let t = try TempFolder(), url = t.file("a.wav")
        try WAVWriter(url).append([1, 2, 3])
        let before = try Data(contentsOf: url)
        #expect(throws: FileProblem.self) { try WAVWriter(url) }
        #expect(try Data(contentsOf: url) == before)
    }

    @Test func repairMakesAnyRestOfAFileWhole() throws {
        let t = try TempFolder(), url = t.file("a.wav")
        let w = try WAVWriter(url)
        try w.append([Int16](repeating: 9, count: 1000))
        try w.close()
        let good = try Data(contentsOf: url)
        let zeros = Data(count: 44) + good.dropFirst(44)
        for (rest, samples) in [(good, 1000), (good + Data([1]), 1000), (good.dropLast(1), 999), (good.prefix(20), 0), (Data(), 0), (zeros, 1000)] {
            try Data(rest).write(to: url)
            #expect(try WAVReader.repair(url) == samples)
            #expect(try WAVReader(url).samples == samples)
            let once = try Data(contentsOf: url)
            #expect(try WAVReader.repair(url) == samples)
            #expect(try Data(contentsOf: url) == once)
        }
    }

    @Test func repairLeavesSomebodyElsesFileAlone() throws {
        let t = try TempFolder(), url = t.file("a.wav")
        var other = Data(WAVHeader.bytes(samples: 100)) + Data(count: 200)
        other[24] = 0x44; other[25] = 0xAC // 44,100 samples per second
        try other.write(to: url)
        #expect(throws: FileProblem.self) { try WAVReader.repair(url) }
        #expect(try Data(contentsOf: url) == other)
    }

    @Test func aVeryLongFileKeepsAValidHeader() {
        let h = WAVHeader.bytes(samples: 3_000_000_000)
        #expect(h.count == 44)
        #expect(Array(h[40..<44]) == [218, 255, 255, 255])
    }

    // MARK: one channel

    private func recorder(_ t: TempFolder) throws -> (ChannelRecorder, URL) {
        let url = t.file("me.wav")
        return (try ChannelRecorder(channel: .me, url: url, syncEvery: 600), url)
    }

    @Test func aGapBecomesSilenceOfTheSameLength() throws {
        let t = try TempFolder(), (r, url) = try recorder(t)
        _ = try r.take(block(.me, 0, 1), elapsed: 1)
        let w = try r.take(block(.me, 3.5, 1, value: 7), elapsed: 5)
        #expect(w.problem == nil && w.block?.start == 3.5)
        try r.close()
        let s = try WAVReader(url).read()
        #expect(s.count == Int(4.5 * 16_000))
        #expect(s[15_999] == 1000 && s[16_000] == 0 && s[55_999] == 0 && s[56_000] == 7)
    }

    @Test func soundThatComesTwiceIsWrittenOnce() throws {
        let t = try TempFolder(), (r, url) = try recorder(t)
        _ = try r.take(block(.me, 0, 1), elapsed: 1)
        #expect(try r.take(block(.me, 0.5, 0.5, value: 7), elapsed: 1).block == nil)
        let w = try r.take(block(.me, 0.5, 1, value: 7), elapsed: 2)
        #expect(w.block?.start == 1 && w.block?.samples.count == 8000)
        try r.close()
        let s = try WAVReader(url).read()
        #expect(s.count == 24_000 && s[15_999] == 1000 && s[16_000] == 7)
    }

    /// Two devices never run at exactly the same speed: here one gives 100 samples too few in a million.
    @Test func bothChannelsStayInStepForHours() throws {
        let t = try TempFolder(), (r, _) = try recorder(t)
        var worst = 0.0, touched = 0.0
        for i in 0..<3600 {
            // The clock says one second per block; the device delivers a little less than that.
            let samples = [Int16](repeating: 3, count: 16_000 - (i % 5 == 0 ? 8 : 0))
            let before = r.seconds, given = Double(samples.count) / 16_000
            _ = try r.take(AudioBlock(channel: .me, start: Double(i), samples: samples), elapsed: Double(i))
            touched += abs(r.seconds - before - given)
            worst = max(worst, abs(r.seconds - Double(i + 1)))
        }
        #expect(worst <= 0.021)
        try r.close()
        // And almost nothing was touched: the device gave 0.36 s too little, and that is what was filled.
        #expect(touched < 0.375)
    }

    /// 500 s would be a gap like any other, had they passed.
    @Test(arguments: [500, 1e7, .infinity, .nan, -400, 1e300]) func aMadClockIsReportedAndCostsNoSound(start: Double) throws {
        let t = try TempFolder(), (r, url) = try recorder(t)
        _ = try r.take(block(.me, 0, 1), elapsed: 1)
        let odd = try r.take(block(.me, start, 1, value: 7), elapsed: 2)
        #expect(odd.problem?.contains("jumped at 00:01") == true)
        #expect(odd.block?.start == 1)
        // The clock goes on from its new time, and then comes back.
        #expect(try r.take(block(.me, start + 1, 1, value: 7), elapsed: 3).block?.start == 2)
        #expect(try r.take(block(.me, 3, 1, value: 8), elapsed: 4).block?.start == 3)
        try r.close()
        #expect(try WAVReader(url).samples == 4 * 16_000)
    }

    @Test func aLongGapIsFilledWhenTheTimeReallyPassed() throws {
        let t = try TempFolder(), (r, _) = try recorder(t)
        _ = try r.take(block(.me, 0, 1), elapsed: 1)
        #expect(try r.take(block(.me, 1800, 1), elapsed: 1801).problem == nil)
        #expect(r.seconds == 1801)
        // The Mac slept through the night: not a file full of silence, and the sound goes on.
        let next = try r.take(block(.me, 30_000, 1), elapsed: 30_001)
        #expect(next.problem != nil && next.block?.start == 1801 && r.seconds == 1802)
        try r.close()
    }

    @Test func quietNoiseIsNotSilence() throws {
        let t = try TempFolder(), (r, _) = try recorder(t)
        _ = try r.take(block(.me, 0, 1), elapsed: 1)
        #expect(r.lastSound == 1 && r.level > 0.02)
        _ = try r.take(block(.me, 1, 30, value: 0), elapsed: 31)
        #expect(r.lastSound == 1 && r.level == 0)
        var hum = [Int16](repeating: 0, count: 16_000)
        hum[9000] = 1
        _ = try r.take(AudioBlock(channel: .me, start: 31, samples: hum), elapsed: 32)
        #expect(r.lastSound == 32)
        try r.close()
    }
}
