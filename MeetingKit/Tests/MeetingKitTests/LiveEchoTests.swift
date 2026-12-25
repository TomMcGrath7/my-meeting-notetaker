import Foundation
import Testing
@testable import MeetingKit

/// All dialogues are invented.
@Suite struct LiveEchoTests {
    private typealias Speech = EchoFilter.Speech

    /// With a time for every word, as an engine gives them.
    private func timed(_ start: Double, _ text: String, pace: Double = 0.35) -> Speech {
        let words = text.split(separator: " ").enumerated().map { i, w in
            Word(String(w), start: start + Double(i) * pace, end: start + Double(i + 1) * pace - 0.05)
        }
        return Speech(start: start, end: words.last!.end, text: text, words: words)
    }

    private func judge(_ mine: Speech, _ theirs: Speech...) -> EchoFilter.Verdict { EchoFilter.judge(mine, against: theirs) }

    @Test(arguments: [
        ("We should send the offer before the end of the week.", "we should send the offer before the end of the week"),
        ("Dan sturen we de offerte v\u{f3}\u{f3}r het einde van de week.", "dan sturen we de offerte voor het einde van de week"),
        ("Der Kundentermin ist auf den n\u{e4}chsten Mittwoch verschoben.", "der Kunden Termin ist auf den nachsten Mittwoch verschoben"),
        ("El almac\u{e9}n estar\u{e1} cerrado hasta el pr\u{f3}ximo lunes.", "el almacen estara serrado hasta el proximo lunes"),
        ("\u{6211}\u{4eec}\u{4e0b}\u{5468}\u{4e8c}\u{4e0a}\u{5348}\u{518d}\u{5f00}\u{4f1a}\u{8ba8}\u{8bba}", "\u{6211}\u{4eec}\u{4e0b}\u{5468}\u{4e8c}\u{4e0a}\u{5348}\u{518d}\u{5f00}\u{4f1a}\u{8ba8}\u{8bba}"),
    ])
    func theOtherSideFromTheLoudspeakerIsAnEcho(them: String, me: String) {
        #expect(judge(timed(10.2, me), timed(10, them)) == .echo)
        // The same without word times, with the edges of the lines a little off.
        #expect(judge(Speech(start: 10.3, end: 14.2, text: me), Speech(start: 10, end: 14, text: them)) == .echo)
    }

    @Test func aMisheardWordInTheMiddleIsStillAnEcho() {
        #expect(judge(timed(5.2, "the warehouse in cooper needs a new roof this year"), timed(5, "The warehouse in Kuopio needs a new roof this year.")) == .echo)
    }

    /// Word times come in steps, so the echo may seem to be a little early.
    @Test func anEchoThatSeemsToBeEarlyByOneStepIsAnEcho() {
        #expect(judge(timed(9.95, "we should send the offer before the end of the week"), timed(10, "We should send the offer before the end of the week.")) == .echo)
    }

    /// The other side has the owner's voice: a colleague in the same room, or a loudspeaker over there.
    @Test(arguments: [0.1, 0.2, 0.3, 0.4, 0.5]) func whoSpokeFirstIsNoEcho(later: Double) {
        let mine = "I will send you the signed contract tomorrow morning", theirs = "I will send you the signed contract tomorrow morning."
        #expect(judge(timed(10, mine), timed(10 + later, theirs)) != .echo)
        #expect(judge(Speech(start: 10, end: 13.2, text: mine), Speech(start: 10 + later, end: 13.2 + later, text: theirs)) != .echo)
        #expect(judge(timed(10, "Yes."), timed(10 + later, "Yes.")) == .own)
    }

    @Test func aPieceOfALongSentenceIsAnEcho() {
        let them = timed(0, "First we look at the budget then at the people and after that at the building in the north")
        #expect(judge(timed(8 * 0.35 + 0.2, "the people and after that at the building"), them) == .echo)
    }

    @Test func anEchoMayBeSpreadOverTwoOfTheirLines() {
        #expect(judge(timed(3.2, "that is settled so what about the invoice"), timed(3, "That is settled."), timed(4.05, "So what about the invoice?")) == .echo)
    }

    @Test(arguments: [
        ("Can you send it today?", "Yes I can send it this afternoon"),
        ("Kun je dat vandaag nog doen?", "Ja dat kan ik vandaag nog wel doen"),
        ("Passt das f\u{fc}r alle?", "F\u{fc}r mich passt das nicht so gut"),
        ("\u{bf}Lo dejamos para el lunes?", "Para m\u{ed} el lunes es imposible"),
    ])
    func anAnswerWithTheSameWordsIsTheOwners(them: String, me: String) {
        let question = timed(10, them)
        #expect(judge(timed(question.end + 0.3, me), question) == .own)
        // Also when they talk at the same time.
        #expect(judge(timed(10.5, me), question) != .echo)
    }

    @Test func repeatingASentenceIsNotAnEcho() {
        let them = timed(10, "So we meet on Friday at ten.")
        #expect(judge(timed(them.end + 0.2, "So we meet on Friday at ten."), them) == .own)
        let short = timed(10, "That is right.")
        #expect(judge(timed(short.end + 0.1, "That is right."), short) == .own)
    }

    @Test(arguments: ["Yes.", "Ja.", "Genau.", "S\u{ed}.", "Okay thanks."]) func theSameShortAnswerIsNeverDropped(word: String) {
        #expect(judge(timed(10.1, word), timed(10, word)) == .doubtful)
        #expect(judge(timed(11.5, word), timed(10, word)) == .own)
        #expect(judge(timed(10.1, word), timed(10, "Shall we continue then")) == .own)
    }

    @Test(arguments: [
        "we send the offer on Friday no wait on Monday",  // own words behind the echo
        "no we send the offer on Friday",                 // and in front of it
        "we send the I disagree offer on Friday",         // and inside
        "we send the offer on Friday never",
    ])
    func ownWordsInAnEchoKeepTheLine(me: String) {
        #expect(judge(timed(10.1, me), timed(10, "We send the offer on Friday.")) == .doubtful)
    }

    /// A short word is easily taken for a part of the long one before it.
    @Test(arguments: [
        ("We talk about the new building.", "we talk about the new building no"),
        ("We talk about the new building tomorrow.", "we talk about the new building no tomorrow"),
        ("Wir verschieben den Kundentermin.", "wir verschieben den Kundentermin nein"),
    ])
    func aShortWordBehindALongOneIsNotLost(them: String, me: String) {
        #expect(judge(timed(10.1, me), timed(10, them)) == .doubtful)
    }

    /// The owner talks over the other side, and the microphone has his words in place of theirs.
    @Test(arguments: [
        ("So we send the offer on Friday to the whole team then.", "so we send the offer not Monday to the whole team then"),
        ("The budget for the new building is two million euros this year.", "the budget for the new building no way million euros this year"),
        ("The meeting with the architect is on the fourth floor.", "the meeting stop the architect is on the wait floor"),
        ("Das Angebot geht am Freitag an das ganze Team.", "das Angebot geht nicht Montag an das ganze Team"),
        // One word that sounds like theirs is still another word, first and last in the line,
        ("So we send the offer on Friday.", "no we send the offer on Friday"),
        ("We send the offer to all of them on Friday.", "we send the offer to all of them on Monday"),
        ("Mein Vorschlag ist dass wir am Freitag liefern.", "nein Vorschlag ist dass wir am Freitag liefern"),
        // and two of them are more than a word misheard.
        ("I think we do now want the bigger room for all of us.", "I think we do not want the bigger zoom for all of us"),
    ])
    func ownWordsInPlaceOfTheirsKeepTheLine(them: String, me: String) {
        #expect(judge(timed(10.1, me), timed(10, them)) == .doubtful)
    }

    @Test func theSameWordsAtAnotherTimeAreTheOwners() {
        #expect(judge(timed(60, "We send the offer on Friday."), timed(10, "We send the offer on Friday.")) == .own)
        #expect(judge(timed(5, "We send the offer on Friday."), timed(10, "We send the offer on Friday.")) == .own)
    }

    @Test func nothingToCompareIsKept() {
        #expect(judge(timed(1, "...")) == .own)
        #expect(judge(Speech(start: 1, end: 2, text: "?!"), timed(1, "Hello there everybody")) == .own)
        #expect(judge(Speech(start: 1, end: 1, text: ""), Speech(start: 1, end: 1, text: "")) == .own)
    }

    @Test func aWholeTranscriptIsCleaned() {
        let all = [
            line(1, "Them", 0, "The new version comes out next Tuesday."),
            line(2, "Me", 0.2, "the new version comes out next Tuesday", channel: .me),
            line(3, "Me", 4, "Then we test it on Monday.", channel: .me),
            line(4, "Them", 7, "Yes."),
            line(5, "Me", 7.1, "Yes.", channel: .me),
        ]
        let (lines, dropped) = EchoFilter.clean(all)
        #expect(lines.map(\.id) == [1, 3, 4, 5] && dropped == 1)
        #expect(lines.map(\.unsure) == [false, false, false, true])
    }
}
