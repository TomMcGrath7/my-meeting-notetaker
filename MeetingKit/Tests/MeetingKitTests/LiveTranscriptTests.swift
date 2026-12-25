import Foundation
import Testing
@testable import MeetingKit

@Suite struct LiveTranscriptTests {
    private func final(_ channel: AudioChannel, _ start: Double, _ end: Double, _ text: String, voice: String? = nil) -> LiveEvent {
        .final(channel: channel, start: start, end: end, text: text, words: [], speaker: voice)
    }

    private func transcript(_ guests: [Person] = []) -> LiveTranscript { LiveTranscript(names: SpeakerNames(owner: "Kim", guests: guests)) }

    /// Plays events at the moment they would come and collects the lines, asking every tenth of a second.
    private func play(_ events: [(at: Double, LiveEvent)], until end: Double, _ t: inout LiveTranscript) -> [TranscriptLine] {
        var lines: [TranscriptLine] = [], rest = events[...]
        for step in 0...Int(end * 10) {
            let now = Double(step) / 10
            while let next = rest.first, next.at <= now { t.add(next.1, now: now); rest = rest.dropFirst() }
            lines += t.release(now: now)
        }
        return lines
    }

    @Test func shortPiecesOfOneVoiceBecomeOneLine() {
        var t = transcript()
        let lines = play([(3, final(.me, 0, 2, "I think")), (5, final(.me, 3, 4, "we should wait.")), (12, final(.me, 8, 11, "Until Monday."))], until: 20, &t)
        #expect(lines.map(\.text) == ["I think we should wait.", "Until Monday."])
        #expect(lines.map(\.start) == [0, 8] && lines.map(\.end) == [4, 11] && lines.map(\.id) == [1, 2])
    }

    @Test func anotherVoiceInThePauseEndsALine() {
        var t = transcript()
        let lines = play([(3, final(.me, 0, 2, "Is that so?")), (3.5, final(.them, 2.2, 2.8, "Yes.")), (5, final(.me, 3.2, 4, "Good."))], until: 20, &t)
        #expect(lines.map(\.text) == ["Is that so?", "Yes.", "Good."])
        #expect(lines.map(\.id) == [1, 2, 3])
    }

    @Test func voicesOfOneChannelAreNotMixed() {
        var t = transcript()
        let lines = play([(2, final(.them, 0, 1, "Hello.", voice: "x")), (3, final(.them, 1.2, 2, "Hi.", voice: "y"))], until: 10, &t)
        #expect(lines.map(\.speaker) == ["Speaker 1", "Speaker 2"])
    }

    @Test func aLineDoesNotGrowForever() {
        var t = transcript()
        let speech: [(at: Double, LiveEvent)] = (0..<30).map { n in
            let start = Double(n) * 3
            return (start + 3, final(.me, start, start + 2.5, "part \(n) of a speech"))
        }
        let lines = play(speech, until: 100, &t)
        #expect(lines.count > 3)
        #expect(lines.allSatisfy { $0.end - $0.start <= 20 })
        #expect(lines.map(\.text).joined(separator: " ") == (0..<30).map { "part \($0) of a speech" }.joined(separator: " "))
    }

    /// The long sentence began first, but is reported last.
    @Test func linesAreNumberedInOrderOfStart() {
        var t = transcript()
        let lines = play([
            (1, .partial(channel: .them, start: 0, text: "So the")),
            (3, final(.me, 1, 2, "Right.")),
            (9, final(.them, 0, 8, "So the plan is to wait.")),
        ], until: 20, &t)
        #expect(lines.map(\.text) == ["So the plan is to wait.", "Right."])
        #expect(lines.map(\.id) == [1, 2])
    }

    @Test func anEngineThatHangsOnOneSideHoldsNothingUpForLong() {
        var t = transcript()
        t.add(.partial(channel: .them, start: 0, text: "So the"), now: 1)
        t.add(final(.me, 1, 2, "Right."), now: 3)
        #expect(t.release(now: 13).isEmpty)
        #expect(t.release(now: 15).map(\.text) == ["Right."])
        // What the window showed is not lost at the end either.
        #expect(t.open == [.them: "So the"])
        #expect(t.finish(now: 20).map(\.text) == ["So the"])
        #expect(t.open.isEmpty)
    }

    /// The engine is ten seconds behind on both sides: order and echo still work.
    @Test func aSlowEngineOnlyMakesLinesLate() {
        var t = transcript()
        let lines = play([
            (15, final(.me, 0.3, 4, "The delivery comes on Tuesday morning")),
            (16, final(.them, 0, 3.8, "The delivery comes on Tuesday morning.")),
            (17, final(.me, 5, 6, "Fine with me.")),
        ], until: 40, &t)
        #expect(lines.map(\.text) == ["The delivery comes on Tuesday morning.", "Fine with me."])
        #expect(t.echoes == 1)
    }

    @Test func whatIsMissingIsOneVisibleLine() {
        var t = transcript()
        var events: [(at: Double, LiveEvent)] = [(2, final(.them, 0, 1, "Before."))]
        for n in 0..<50 {
            let start = 2 + Double(n) / 10
            events.append((start + 1, .missed(channel: .them, start: start, end: start + 0.1, reason: "too slow")))
        }
        events.append((12, final(.them, 8, 11, "After.")))
        let lines = play(events, until: 20, &t)
        #expect(lines.map(\.text) == ["Before.", "", "After."])
        #expect(lines.map(\.missing) == [nil, "too slow", nil])
        #expect(lines[1].start == 2 && lines[1].end == 7)
    }

    /// Two parts of the app report holes, so an older piece can come after a newer one.
    @Test func anOlderPieceOfAHoleIsNotSwallowed() {
        var t = transcript()
        for start in [16.0, 15, 2, 3, 17] { t.add(.missed(channel: .them, start: start, end: start + 1, reason: "crash"), now: 18) }
        let lines = t.finish(now: 18)
        #expect(lines.map(\.start) == [2, 15] && lines.map(\.end) == [4, 18])
    }

    /// The newer sound was given up first, and the older pieces came one by one.
    @Test func aHoleReportedFromBothEndsIsOneLine() {
        var t = transcript()
        t.add(.missed(channel: .me, start: 5, end: 30, reason: "crash"), now: 30)
        for start in 0..<5 { t.add(.missed(channel: .me, start: Double(start), end: Double(start) + 1, reason: "crash"), now: 30) }
        t.add(.missed(channel: .them, start: 30, end: 31, reason: "crash"), now: 31)
        t.add(.missed(channel: .me, start: 30, end: 31, reason: "too slow"), now: 31)
        let lines = t.finish(now: 31)
        #expect(lines.map(\.start) == [0, 30, 30] && lines.map(\.end) == [30, 31, 31])
    }

    @Test func wordsBetweenTwoHolesStayBetweenThem() {
        var t = transcript()
        t.add(.missed(channel: .me, start: 0, end: 2, reason: "crash"), now: 2)
        t.add(final(.me, 2.1, 2.9, "Yes."), now: 3)
        t.add(.missed(channel: .me, start: 3, end: 4, reason: "crash"), now: 4)
        let lines = t.finish(now: 4)
        #expect(lines.map(\.text) == ["", "Yes.", ""] && lines.map(\.end) == [2, 2.9, 4])
        // A hole with another reason is no different.
        var u = transcript()
        for (start, why) in [(0.0, "crash"), (1.0, "too slow"), (2.0, "crash")] {
            u.add(.missed(channel: .me, start: start, end: start + 1, reason: why), now: 3)
        }
        #expect(u.finish(now: 3).map(\.missing) == ["crash", "too slow", "crash"])
    }

    @Test func aGuessAboutLostSoundDisappears() {
        var t = transcript()
        t.add(.partial(channel: .me, start: 5, text: "lost wor"), now: 6)
        t.add(.missed(channel: .me, start: 5, end: 9, reason: "crash"), now: 9)
        #expect(t.open.isEmpty)
        #expect(t.finish(now: 10).map(\.missing) == ["crash"])
    }

    @Test func onlyTheEchoLeavesALineNotTheOwnersWords() {
        var t = transcript()
        let lines = play([
            (5, final(.them, 0, 4, "We could also move the meeting to Thursday.")),
            (5.1, final(.me, 0.2, 4.2, "we could also move the meeting to Thursday")),
            (7, final(.me, 5, 6, "Thursday is fine.")),
        ], until: 20, &t)
        #expect(lines.map(\.text) == ["We could also move the meeting to Thursday.", "Thursday is fine."])
        #expect(lines[1].start == 5 && !lines[1].unsure)
        #expect(t.echoes == 1)
    }

    /// The other side's microphone hears the owner, so the owner's words come back a moment later.
    @Test func whatTheOwnerSaidFirstStaysTheOwners() {
        let text = "I will send you the signed contract tomorrow morning"
        func said(_ channel: AudioChannel, _ start: Double) -> LiveEvent {
            let words = text.split(separator: " ").enumerated().map { Word(String($1), start: start + Double($0) * 0.35, end: start + Double($0) * 0.35 + 0.3) }
            return .final(channel: channel, start: start, end: words.last!.end, text: text, words: words, speaker: nil)
        }
        var t = transcript([Person(name: "Anna Example")])
        let lines = play([(14, said(.me, 10)), (14.3, said(.them, 10.3))], until: 30, &t)
        #expect(lines.map(\.speaker) == ["Kim", "Anna Example"] && lines.map(\.text) == [text, text])
        #expect(t.echoes == 0)
    }

    /// The other side has not come to the end of its line yet, so there is only a guess to compare with.
    @Test func anEchoIsAlsoFoundInAGuess() {
        var t = transcript()
        t.add(.partial(channel: .them, start: 0, text: "Let me first explain how the new building will look"), now: 5)
        t.add(final(.me, 0.2, 5, "let me first explain how the new building"), now: 6)
        #expect(t.release(now: 17.5) == [])
        #expect(t.echoes == 1)
    }

    @Test func emptyAndOddEventsMakeNoLines() {
        var t = transcript()
        t.add(.partial(channel: .me, start: 1, text: "hm"), now: 2)
        t.add(final(.me, 1, 2, "  "), now: 3)
        #expect(t.open.isEmpty)
        t.add(final(.me, .nan, 2, "x"), now: 3)
        t.add(.missed(channel: .me, start: 4, end: 4, reason: "nothing"), now: 4)
        t.add(final(.me, 5, 3, "backwards"), now: 6)
        #expect(t.finish(now: 9).map(\.text) == ["backwards"])
    }

    @Test func nothingPilesUpInALongCall() {
        var t = transcript(), count = 0, most = 0
        func held(_ name: String) -> Int {
            Mirror(reflecting: t).children.first { $0.label == name }.map { Mirror(reflecting: $0.value).children.count } ?? .max
        }
        for n in 0..<5000 {
            let at = Double(n * 4)
            t.add(final(n % 2 == 0 ? .me : .them, at, at + 3, "number \(n)"), now: at + 4)
            count += t.release(now: at + 4).count
            most = max(most, held("drafts"))
        }
        count += t.finish(now: 20_004).count
        #expect(count == 5000)
        #expect(most > 0 && most < 10 && held("drafts") == 0)
        #expect(held("theirs") < 40)
    }

    /// The engine began a line of the microphone and never came back to it.
    @Test func aGuessNobodyFinishesHoldsNothingUp() {
        var t = transcript(), late = 0
        t.add(.partial(channel: .me, start: 5, text: "hm"), now: 6)
        for n in 0..<1000 {
            let at = 100 + Double(n * 7)
            t.add(final(.them, at, at + 3, "number \(n)"), now: at + 4)
            if t.release(now: at + 6).count != 1 { late += 1 }
        }
        #expect(late == 0)
        let theirs = Mirror(reflecting: t).children.first { $0.label == "theirs" }.map { Mirror(reflecting: $0.value).children.count }
        #expect((theirs ?? .max) < 40)
        #expect(t.open == [.me: "hm"])
    }
}
