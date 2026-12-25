import Foundation
#if os(macOS)
import AVFoundation
import EventKit
#endif

/// The three things macOS lets the owner refuse. Ask from the app itself, started by a double click or with
/// `open`: a program started in Terminal asks in Terminal's name, and the app then records silence.
public enum Permission: String, CaseIterable, Sendable {
    case microphone, systemSound, calendar

    /// `unknown`: macOS does not say, which is always so for system sound until it was heard once.
    public enum State: String, Sendable { case granted, denied, notAsked, unknown }

    /// The key in Info.plist that must hold `reason`. Without it macOS never asks.
    public var infoKey: String {
        switch self {
        case .microphone: return "NSMicrophoneUsageDescription"
        case .systemSound: return "NSAudioCaptureUsageDescription"
        case .calendar: return "NSCalendarsFullAccessUsageDescription"
        }
    }

    /// Why the app wants it, for Info.plist and for the owner.
    public var reason: String {
        switch self {
        case .microphone: return "Your side of a call is recorded and written down on this Mac."
        case .systemSound: return "The other side of a call is recorded and written down on this Mac."
        case .calendar: return "You are asked about taking notes when a call in your calendar begins."
        }
    }

    /// What goes on without it.
    public var without: String {
        switch self {
        case .microphone: return "Without it only the other side is recorded and written down."
        case .systemSound: return "Without it only your own voice is recorded and written down."
        case .calendar:
            return "Without it calls are still noticed by the microphone, but they have no title and no names."
        }
    }

    /// What the owner has to do after a no. Not while something is recorded: it would end that.
    public var howToAllow: String { "Allow it in \(page), then start the app again." }

    /// Where in System Settings it is allowed.
    var page: String {
        let name: String
        switch self {
        case .microphone: name = "Microphone"
        case .systemSound:
            // macOS 15 gave the page another name.
            if #available(macOS 15, *) { name = "Screen & System Audio Recording" } else { name = "Screen Recording" }
        case .calendar: name = "Calendars"
        }
        return "System Settings > Privacy & Security > \(name)"
    }

    /// Opens that page of System Settings. A name macOS does not know opens System Settings at the top.
    public var settings: URL? {
        let page: String
        switch self {
        case .microphone: page = "Privacy_Microphone"
        case .systemSound: page = "Privacy_ScreenCapture"
        case .calendar: page = "Privacy_Calendars"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(page)")
    }

    /// Whether system sound that was heard at some time still proves the permission. Good for a month: long enough
    /// not to nag, short enough to notice that it was taken back. And only for the build that heard it: a new one can
    /// have lost the permission without a word, see Signing.md.
    static func isFresh(heard: Date?, built: Date?, now: Date) -> Bool {
        guard let heard, heard > built ?? .distantPast else { return false }
        let age = now.timeIntervalSince(heard)
        return age >= 0 && age < 30 * 86_400
    }
}

#if os(macOS)
extension Permission {
    /// What macOS says now, without asking the owner.
    public var state: State {
        switch self {
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return .granted
            case .notDetermined: return .notAsked
            default: return .denied
            }
        case .systemSound:
            let heard = UserDefaults.standard.object(forKey: Self.heardKey) as? Date
            return Self.isFresh(heard: heard, built: Self.built, now: Date()) ? .granted : .unknown
        case .calendar:
            switch EKEventStore.authorizationStatus(for: .event) {
            case .fullAccess: return .granted
            // macOS can go on saying this after a yes until the app is started again, so the answer to our own
            // question counts more (amanu, measured in August 2026).
            case .notDetermined: return MacCalendar.wasAllowed.use({ $0 }) ? .granted : .notAsked
            default: return .denied   // also "may only add events", which is of no use here
            }
        }
    }

    /// Asks the owner where macOS still allows that, and says how it stands afterwards.
    ///
    /// For system sound the only question there is is to try: this plays a short tick and listens for it.
    /// While macOS's question is still open that says `denied`; try again after answering it.
    public func request() async -> State {
        let before = state
        guard before == .notAsked || self == .systemSound else { return before }
        // Without its sentence in Info.plist macOS refuses, or ends the app on the spot.
        guard Bundle.main.object(forInfoDictionaryKey: infoKey) != nil else { return before }
        switch self {
        case .microphone:
            return await AVCaptureDevice.requestAccess(for: .audio) ? .granted : .denied
        case .calendar:
            return await MacCalendar.askForAccess() ? .granted : .denied
        case .systemSound:
            let heard = await withCheckedContinuation { (answer: CheckedContinuation<Bool?, Never>) in
                // On a thread of its own: it waits for as long as macOS keeps the question open.
                Thread.detachNewThread { answer.resume(returning: systemSoundIsHeard()) }
            }
            guard let heard else { return .unknown }
            // Heard once, but not now: the permission may have been taken back, so the old proof no longer counts.
            if heard { Self.rememberSystemSound() } else { UserDefaults.standard.removeObject(forKey: Self.heardKey) }
            return heard ? .granted : .denied
        }
    }

    private static let heardKey = "MeetingMac.systemSoundHeard"

    /// Sound that was heard is the only proof there is.
    static func rememberSystemSound() { UserDefaults.standard.set(Date(), forKey: heardKey) }

    private static var built: Date? {
        try? Bundle.main.executableURL?.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
}
#endif
