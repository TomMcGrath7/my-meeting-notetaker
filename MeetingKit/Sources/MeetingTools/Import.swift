import Foundation
import MeetingKit

extension Command {
    /// `meetings import <folder>`: what `notetaker.py` wrote becomes meetings.
    func importOldRuns() throws -> Int32 {
        guard let folder = typed.words.first else { throw UsageProblem("Which folder? Give the one in which the output of notetaker.py is.") }
        try nothingMore(1)
        let dryRun = typed.switches.contains("dry-run")
        let runs = try ImportOldRuns(store: store, owner: settings.owner, timeZone: library.clock.timeZone)
            .run(URL(fileURLWithPath: (folder as NSString).expandingTildeInPath, isDirectory: true), dryRun: dryRun)
        let hasFailed = runs.contains { if case .failed = $0.outcome { true } else { false } }
        if typed.json {
            struct Out: Encodable { var dryRun: Bool; var runs: [Row] }
            print(Out(dryRun: dryRun, runs: runs.map(Row.init)))
            return hasFailed ? 1 : 0
        }
        for run in runs {
            let name = "\"\(SafeText.line(run.title))\"" + (run.start.map { ", \(library.clock.show($0))" } ?? "")
            switch run.outcome {
            case .made(let id): console.out("made         \(SafeText.line(id.rawValue))\n")
            case .wouldMake: console.out("would make   \(name), \(several(run.lines, "line"))\(run.hasNotes ? ", notes" : "")\(run.hasSound ? ", sound" : "")\n")
            case .isThere(let what): console.out("is there     \(SafeText.line(what))\n")
            case .failed(let why): console.out("NOT READ     \(SafeText.line(why))\n")
            }
            console.out("             from \(SafeText.line(run.folder.path))\n")
            if case .isThere = run.outcome { continue }
            for doubt in run.doubts { console.out("             \(SafeText.line(doubt))\n") }
        }
        if dryRun { console.err("Nothing was written. Without --dry-run the meetings are made.\n") }
        return hasFailed ? 1 : 0
    }

    private struct Row: Encodable {
        var folder: String
        var title: String
        var start: Date?
        var lines: Int
        var notes: Bool
        var sound: Bool
        var doubts: [String]
        /// "made", "would make", "is there" or "not read".
        var outcome: String
        /// The id of the meeting, the folder with the same recording, or why it was not read.
        var what: String?

        init(_ run: ImportOldRuns.Run) {
            folder = run.folder.path
            title = run.title
            start = run.start
            lines = run.lines
            notes = run.hasNotes
            sound = run.hasSound
            doubts = run.doubts
            switch run.outcome {
            case .made(let id): (outcome, what) = ("made", id.rawValue)
            case .wouldMake: (outcome, what) = ("would make", nil)
            case .isThere(let place): (outcome, what) = ("is there", place)
            case .failed(let why): (outcome, what) = ("not read", why)
            }
        }
    }
}
