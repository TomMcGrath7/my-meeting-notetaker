import Foundation

/// Who said a line. The microphone is the owner, that is known. Who speaks on the other side is only
/// known when nothing else is possible; everything beyond that is marked as a guess.
public struct SpeakerNames: Sendable, Equatable {
    private let owner: String
    /// The other person, when the calendar names exactly one.
    private let guest: String?
    /// The engine's own labels for the voices of the other side, in the order they were first heard.
    private var voices: [String] = []

    public init(owner: String?, guests: [Person]) {
        self.owner = Self.clean(owner ?? "") ?? SpeakerName.me
        let names = guests.map { Self.clean($0.name) ?? Self.clean($0.email ?? "") }
        guest = names.count == 1 ? names[0] : nil
    }

    /// `voice` is the engine's label for the voice, nil when the engine cannot tell voices apart.
    public mutating func name(_ channel: AudioChannel, voice: String?) -> (name: String, unsure: Bool) {
        if channel == .me { return (owner, false) }
        guard let voice else {
            // One guest was invited, but nobody can say that only one voice was heard.
            if let guest, voices.isEmpty, channel == .them { return (guest, true) }
            return (SpeakerName.them, channel == .mixed)
        }
        let index = voices.firstIndex(of: voice) ?? voices.count
        if index == voices.count { voices.append(voice) }
        let number = index + 1
        // The first voice keeps the guest's name when a second one turns up, so that one voice has one
        // name in the whole transcript; from then on it is a guess.
        if let guest, number == 1, channel == .them { return (guest, voices.count > 1) }
        return ("Speaker \(number)", false)
    }

    /// Names come from calendars: one line, no more than fits beside a text.
    private static func clean(_ name: String) -> String? {
        let one = name.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        return one.isEmpty ? nil : String(one.prefix(80))
    }
}
