import Testing
@testable import MeetingKit

@Suite struct SpeakersTests {
    private let anna = Person(name: "Anna Example", email: "anna@example.com")

    @Test func theMicrophoneIsTheOwner() {
        var n = SpeakerNames(owner: " Kim\nExample ", guests: [])
        #expect(n.name(.me, voice: nil) == ("Kim Example", false))
        #expect(n.name(.me, voice: "7") == ("Kim Example", false))
        var nameless = SpeakerNames(owner: "  ", guests: [])
        #expect(nameless.name(.me, voice: nil) == ("Me", false))
    }

    @Test func oneGuestAndOneVoiceIsThatGuest() {
        var n = SpeakerNames(owner: nil, guests: [anna])
        #expect(n.name(.them, voice: "a") == ("Anna Example", false))
        #expect(n.name(.them, voice: "a") == ("Anna Example", false))
        // Somebody else is there too: the name stays with its voice, but is now a guess.
        #expect(n.name(.them, voice: "b") == ("Speaker 2", false))
        #expect(n.name(.them, voice: "a") == ("Anna Example", true))
        #expect(n.name(.them, voice: nil) == ("Them", false))
    }

    @Test func oneGuestIsAGuessWhenVoicesAreNotToldApart() {
        var n = SpeakerNames(owner: nil, guests: [anna])
        #expect(n.name(.them, voice: nil) == ("Anna Example", true))
    }

    @Test func severalGuestsAreNotGuessed() {
        var n = SpeakerNames(owner: nil, guests: [anna, Person(name: "Ben Example")])
        #expect(n.name(.them, voice: nil) == ("Them", false))
        #expect(n.name(.them, voice: "spk_9") == ("Speaker 1", false))
        #expect(n.name(.them, voice: "spk_2") == ("Speaker 2", false))
        #expect(n.name(.them, voice: "spk_9") == ("Speaker 1", false))
    }

    @Test func aGuestWithoutANameIsTheirAddressOrNobody() {
        var byMail = SpeakerNames(owner: nil, guests: [Person(name: " ", email: "anna@example.com")])
        #expect(byMail.name(.them, voice: nil).name == "anna@example.com")
        var nobody = SpeakerNames(owner: nil, guests: [Person(name: "")])
        #expect(nobody.name(.them, voice: nil) == ("Them", false))
        var long = SpeakerNames(owner: nil, guests: [Person(name: String(repeating: "x", count: 5000))])
        #expect(long.name(.them, voice: nil).name.count == 80)
    }
}
