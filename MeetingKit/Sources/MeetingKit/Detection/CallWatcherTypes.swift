import Foundation

// What goes into a `CallWatcher` and what comes out.

extension CallWatcher {
    /// Names one question. An answer to a question that is no longer open is ignored.
    public struct QuestionID: Hashable, Codable, Sendable { public let number: Int }
    /// Names one recording, so that a late word about an old one is never taken for the new one.
    public struct RecordingID: Hashable, Codable, Sendable { public let number: Int }

    /// What to do when an app has a call.
    public enum Rule: String, Codable, Sendable, CaseIterable { case ask, always, never }

    public struct Settings: Codable, Equatable, Sendable {
        /// How long before the start in the calendar to ask, in seconds like all times here.
        public var askBefore: TimeInterval = 60
        /// How long after the start it is still worth asking.
        public var askAfterStart: TimeInterval = 10 * 60
        /// How long a question stays on the screen.
        public var showQuestion: TimeInterval = 5 * 60
        /// A shorter break in the use of the microphone does not count as one.
        public var debounce: TimeInterval = 0.5
        /// How long a call app must hold the microphone before we ask.
        public var holdCallApp: TimeInterval = 3
        /// The same for a browser or an unknown app, which may only try the microphone.
        public var holdOther: TimeInterval = 15
        /// The same for a messenger that plays no sound: most voice messages are shorter.
        public var holdMessenger: TimeInterval = 20
        /// How long the microphone must be free before the call counts as over. Longer than a change of headset takes.
        public var letGo: TimeInterval = 5
        /// How long the owner has to say "go on" before a recording ends that may be over.
        public var countdown: TimeInterval = 30
        /// How long a page may be muted, and give the microphone back, before "not now" is forgotten.
        public var mutedPage: TimeInterval = 2 * 60
        /// Silence on both sides after which we ask whether the call is over.
        public var silence: TimeInterval = 10 * 60
        /// How long after the end in the calendar we ask the same, if it is quiet too.
        public var overrun: TimeInterval = 5 * 60
        /// What to do for an app, by `KnownApp.id`; any bundle id of the app will do. Apps that are not named
        /// here are asked about, except those of the kind `never`.
        public var rules: [String: Rule] = [:]

        public init() {}

        /// A key that is not there keeps its default, so that settings of an older version can be read.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func read(_ value: inout TimeInterval, _ key: CodingKeys) throws {
                value = try c.decodeIfPresent(TimeInterval.self, forKey: key) ?? value
            }
            try read(&askBefore, .askBefore)
            try read(&askAfterStart, .askAfterStart)
            try read(&showQuestion, .showQuestion)
            try read(&debounce, .debounce)
            try read(&holdCallApp, .holdCallApp)
            try read(&holdOther, .holdOther)
            try read(&holdMessenger, .holdMessenger)
            try read(&letGo, .letGo)
            try read(&countdown, .countdown)
            try read(&mutedPage, .mutedPage)
            try read(&silence, .silence)
            try read(&overrun, .overrun)
            rules = try c.decodeIfPresent([String: Rule].self, forKey: .rules) ?? [:]
        }
    }

    /// "Do you want to take notes?"
    public struct Question: Equatable, Sendable {
        public let id: QuestionID
        public let context: CallContext
        /// The app that holds the microphone. Offer "never for this app" only when there is one.
        public let app: KnownApp?
        /// How long to show it. The watcher withdraws it by itself after that.
        public let showFor: TimeInterval
    }

    /// "Is the call over?"
    public struct StopQuestion: Equatable, Sendable {
        public enum Cause: Equatable, Sendable {
            /// The app let go of the microphone, but it may only be muted. With a countdown, unless the
            /// recording began without a call and may be about something else.
            case microphoneFree
            /// The app was gone from the microphone for a moment, just when another event in the calendar begins:
            /// the next call, or the same one after the page was loaded anew. Or a call of the next event joined the
            /// recording of a meeting in a room, or of one that went on without its app. Without a countdown, and
            /// withdrawn when that event is over or cancelled.
            case nextCall
            /// Nothing was heard on either side for a long time.
            case silence
            /// The end in the calendar has passed and it is quiet.
            case eventOver
        }
        public let id: QuestionID
        public let recording: RecordingID
        public let cause: Cause
        /// Without an answer the recording ends after this time. Nil: it goes on until there is an answer.
        public let countdown: TimeInterval?
    }

    public enum Answer: Equatable, Sendable {
        case yes
        /// Not this call. The next one is asked about again.
        case notNow
        /// Never for the app in the question. Without an app it means "not now".
        case neverForApp
    }

    public enum Input: Equatable, Sendable {
        /// About once a second, always. All waiting is measured with it.
        case tick
        /// The whole set, at the start and at every change.
        case micUsers(Set<MicUser>)
        /// All events around now (an hour back, a few hours ahead), at the start and at every change.
        case calendar([CalendarEvent])
        /// The call in this app is over although it may keep the microphone, as Teams does.
        case callEnded(bundleID: String)
        case answer(QuestionID, Answer)
        case answerStop(QuestionID, stop: Bool)
        /// The owner pressed "record" or "stop", with or without a question on the screen.
        case startByHand
        case stopByHand
        /// What became of `Action.start`. "Ended" is for a recording that broke off without `Action.stop`.
        case recordingStarted(RecordingID)
        case recordingFailed(RecordingID)
        case recordingEnded(RecordingID)
        /// How long each side has been silent, every few seconds during a recording. A side that is not
        /// recorded counts as silent all along.
        case silence(me: TimeInterval, them: TimeInterval)
        /// From `willSleep` to `didWake` nothing is asked or recorded. When only `didWake` comes, within ten seconds
        /// of a gap of ten seconds or more in the inputs, the Mac is taken to have slept in that gap.
        case willSleep
        case didWake
        case settings(Settings)
    }

    public enum StopReason: String, Equatable, Codable, Sendable {
        /// The app let go of the microphone, or the countdown of the question ran out.
        case callEnded
        /// The owner pressed stop or answered that the call is over.
        case owner
        /// Another call from the calendar has begun, in another app or by the owner's word. It gets a question, and
        /// a meeting, of its own.
        case nextCall
        case sleep
    }

    /// To be carried out in this order. A `stop` may be followed at once by the `ask` for the next call.
    public enum Action: Equatable, Sendable {
        case ask(Question)
        case askToStop(StopQuestion)
        /// Take the question off the screen: nobody answered in time, or it is no longer true. Never comes
        /// for a question that was answered.
        case withdraw(QuestionID)
        case start(RecordingID, CallContext)
        /// More is known about the running recording than at its start: the app, or the event. An app that may be in
        /// the next call is not named while the question about that is open.
        case update(RecordingID, CallContext)
        /// `at` is when the call ended if that is known, less than a minute before now with the usual settings.
        /// Otherwise it is now, or the moment the Mac went to sleep.
        case stop(RecordingID, StopReason, at: Date)
        /// The owner's "never for this app". Save it with the settings.
        case saveRule(app: String, Rule)
    }

    /// For a menu or a window.
    public enum State: Equatable, Sendable {
        case idle
        case asking(Question)
        /// `Action.start` was given and nothing has been heard yet.
        case starting(RecordingID, CallContext)
        case recording(RecordingID, CallContext)
    }
}
