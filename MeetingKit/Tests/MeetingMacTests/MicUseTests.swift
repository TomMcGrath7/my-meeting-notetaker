import Foundation
import MeetingKit
import Testing
@testable import MeetingMac

/// Answers as Core Audio gives them, counted. Nil in a value: no answer to that question.
private final class PretendAnswers: MicAnswers {
    struct Device { var hasInput: Bool? = true; var isRunning = false }
    struct Program { var name: String; var records: Bool? = false; var plays = false; var isThisApp = false }
    var all: [UInt32: Device]? = [10: Device()]
    var running: [UInt32: Program]? = [:]
    var teamsNote: Bool? = false
    var asked: [String: Int] = [:]

    private func count(_ what: String) { asked[what, default: 0] += 1 }
    func devices() -> [UInt32]? { count("devices"); return all?.keys.sorted() }
    func hasInput(_ device: UInt32) -> Bool? { count("hasInput"); return all?[device]?.hasInput }
    func isRunning(_ device: UInt32) -> Bool { count("isRunning"); return all?[device]?.isRunning ?? false }
    func programs() -> [UInt32]? { count("programs"); return running?.keys.sorted() }
    func isRecording(_ program: UInt32) -> Bool? { count("isRecording"); return running?[program]?.records }
    func isPlaying(_ program: UInt32) -> Bool { count("isPlaying"); return running?[program]?.plays ?? false }
    func describe(_ program: UInt32) -> AudioProgram? {
        count("describe")
        guard let found = running?[program] else { return nil }
        return AudioProgram(pid: 7, bundleID: found.name, path: nil, thisApp: (found.isThisApp ? 7 : 1, nil),
                            bundleOf: { _ in nil })
    }
    func teamsIsInCall() -> Bool? { count("teams"); return teamsNote }
}

@Suite struct MicWatcherTests {
    private let mac = PretendAnswers()
    private var watcher = MicWatcher()
    private var time = 0.0
    private var ended: [String] = []

    /// So many looks, 1.5 s apart, and all news they brought.
    private mutating func look(_ times: Int = 1) -> [Set<String>] {
        var news: [Set<String>] = []
        for _ in 0..<times {
            time += 1.5
            let look = watcher.look(mac, now: time)
            if let users = look.users { news.append(Set(users.map(\.bundleID))) }
            if let app = look.endedCall { ended.append(app) }
        }
        return news
    }

    private mutating func startZoom() {
        #expect(look() == [[]])
        mac.running = [1: .init(name: "zoom", records: true, plays: true)]
        mac.all?[10]?.isRunning = true
        #expect(look() == [["zoom"]])
    }

    /// The input of a headset can show up a moment after the headset, and macOS does not tell when.
    @Test mutating func aCallThatMovesToANewHeadsetIsNotOver() {
        startZoom()
        _ = look(30)
        mac.all = [10: .init(), 12: .init(hasInput: false, isRunning: true)]
        watcher.devicesChanged()
        #expect(look(3).isEmpty)
        mac.all?[12]?.hasInput = true
        #expect(look(30).isEmpty)
        mac.running?[1]?.records = false
        mac.all?[12]?.isRunning = false
        #expect(look() == [[]])
    }

    @Test mutating func aCallOnAHeadsetThatHasJustComeIsNoticedAtOnce() {
        _ = look(30)
        mac.all?[12] = .init(hasInput: false)
        watcher.devicesChanged()
        _ = look()
        mac.all?[12] = .init(hasInput: true, isRunning: true)
        mac.running = [1: .init(name: "zoom", records: true)]
        #expect(look() == [["zoom"]])
    }

    @Test mutating func noAnswerIsNotTheEndOfACall() {
        startZoom()
        mac.all?[10]?.isRunning = false   // what a question that fails looks like
        #expect(look(3).isEmpty)
        mac.running?[1]?.records = nil
        #expect(look(3).isEmpty)
        let before = mac.running
        mac.running = nil
        #expect(look(3).isEmpty)
        mac.all = nil
        watcher.serviceRestarted()
        #expect(look(30).isEmpty)
        mac.running = before
        mac.running?[1] = nil
        #expect(look() == [[]])
    }

    /// The programs come back one by one, and at first without an answer.
    @Test mutating func aRestartOfTheAudioServiceIsNotTheEndOfACall() {
        startZoom()
        watcher.serviceRestarted()
        mac.running = [:]
        #expect(look(3).isEmpty)
        mac.running = [5: .init(name: "zoom", records: nil, plays: true)]
        #expect(look(2).isEmpty)
        mac.running?[5]?.records = true
        #expect(look(20).isEmpty)
        watcher.serviceRestarted()
        mac.running = [:]   // this time the call did end
        #expect(look(6).isEmpty)
        #expect(look(4) == [[]])
    }

    @Test mutating func aNumberThatIsGivenOutAgainGetsItsNewName() {
        startZoom()
        mac.running = [:]
        #expect(look() == [[]])
        mac.running = [1: .init(name: "whatsapp", records: true)]
        #expect(look() == [["whatsapp"]])
    }

    @Test mutating func nobodyRecordingCostsOneQuestionForEachInput() {
        mac.all = [10: .init(), 11: .init(hasInput: false), 12: .init()]
        for number in 1...40 { mac.running?[UInt32(number)] = .init(name: "quiet \(number)", plays: true) }
        _ = look(19)
        mac.asked = [:]
        _ = look(18)
        #expect(mac.asked == ["isRunning": 36, "devices": 1, "hasInput": 3])
    }

    @Test mutating func namesAreAskedOnceAndThisAppIsNeverNamed() {
        startZoom()
        mac.running?[2] = .init(name: "notes", records: true, isThisApp: true)
        #expect(look(10).isEmpty)
        #expect(mac.asked["describe"] == 2)
    }

    @Test mutating func aTeamsCallEndsWithItsNoteAndTheNextOneIsNoticed() {
        #expect(look() == [[]])
        mac.running = [1: .init(name: "com.microsoft.teams2", records: true)]
        mac.all?[10]?.isRunning = true
        mac.teamsNote = true
        #expect(look(6) == [["com.microsoft.teams2"]])
        mac.teamsNote = false
        #expect(look(12).isEmpty && ended.isEmpty)
        #expect(look(18) == [[]] && ended == ["com.microsoft.teams2"])
        mac.teamsNote = true
        #expect(look(3) == [["com.microsoft.teams2"]])
    }

    /// Its note is there at one look only.
    @Test mutating func aVeryShortTeamsCallEndsToo() {
        #expect(look() == [[]])
        mac.running = [1: .init(name: "com.microsoft.teams2", records: true)]
        mac.all?[10]?.isRunning = true
        mac.teamsNote = true
        #expect(look() == [["com.microsoft.teams2"]])
        mac.teamsNote = false
        #expect(look(20) == [[]] && ended == ["com.microsoft.teams2"])
    }
}

@Suite struct AudioProgramTests {
    let helper = "/Applications/Google Chrome.app/Contents/Frameworks/X/Google Chrome Helper.app/Contents/MacOS/Helper"

    @Test func helpersBelongToTheirApp() {
        let named = AudioProgram(pid: 5, bundleID: "com.google.Chrome.helper", path: helper, thisApp: (1, "me"),
                                 bundleOf: { _ in nil })
        #expect(named.bundleID == "com.google.Chrome.helper" && named.name == "Google Chrome" && !named.isThisApp)
        let unnamed = AudioProgram(pid: 6, bundleID: nil, path: helper, thisApp: (1, nil),
                                   bundleOf: { $0 == "/Applications/Google Chrome.app" ? "com.google.Chrome" : nil })
        #expect(unnamed.bundleID == "com.google.Chrome")
        #expect(micUsers(recording: [named], playing: [unnamed]).first?.isPlaying == true)
        #expect(micUsers(recording: [named], playing: []).first?.isPlaying == false)
    }

    @Test func aProgramWithoutAnAppIsKnownByItsPath() {
        let tool = AudioProgram(pid: 7, bundleID: nil, path: "/usr/local/bin/sox", thisApp: (1, nil),
                                bundleOf: { _ in nil })
        #expect(tool.bundleID == "/usr/local/bin/sox" && tool.name == "sox")
    }

    @Test func thisAppIsKnownByItsNumberAndByItsName() {
        #expect(AudioProgram(pid: 1, bundleID: "z", path: nil, thisApp: (1, nil), bundleOf: { _ in nil }).isThisApp)
        #expect(AudioProgram(pid: 9, bundleID: "me", path: nil, thisApp: (1, "me"), bundleOf: { _ in nil }).isThisApp)
    }

    @Test func theNoteOfATeamsCallIsRecognised() {
        #expect(TeamsCall.isInCall(notes: ["x", "Microsoft Teams Call in progress"]))
        #expect(!TeamsCall.isInCall(notes: ["Video Wake Lock"]))
    }
}
