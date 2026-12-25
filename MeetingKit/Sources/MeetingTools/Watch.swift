import Foundation
import MeetingKit

extension Command {
    private enum News: Sendable {
        case input(CallWatcher.Input)
        case note(String)
        case end
    }

    /// `meetings watch`: what the app would see and ask right now. Records nothing, and ends with Ctrl-C.
    func watch() async throws {
        try nothingMore(0)
        if typed.json { throw UsageProblem("\"watch\" tells its story to a person. It has no JSON.") }
        let file = typed.values["calendar"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        if devices == nil, file == nil {
            throw ToolProblem("Who uses the microphone can only be seen on a Mac. With --calendar <file.ics> this shows what the calendar alone would do.")
        }
        // Before anything that takes time: Ctrl-C must always end this with a good exit code.
        let interrupts = Interrupts()
        defer { interrupts.end() }
        let clock = library.clock, console = console
        @Sendable func say(_ text: String) { console.out("\(clock.second(clock.now()))  \(text)\n") }
        console.err("Watching with the rules of the app. Nothing is recorded, and nothing is asked. Ctrl-C ends it.\n")

        let (news, out) = AsyncStream<News>.makeStream()
        var helpers: [Task<Void, Never>] = []
        defer { for helper in helpers { helper.cancel() } }
        helpers.append(Task { for await _ in interrupts.news { out.yield(.end) } })

        // Kept until the end: when it goes, macOS stops telling.
        let microphone = devices?.microphone()
        defer { withExtendedLifetime(microphone) {} }
        if let microphone {
            let users = microphone.use.users, ended = microphone.endedCalls
            helpers.append(Task { for await now in users { out.yield(.input(.micUsers(now))) } })
            helpers.append(Task { for await app in ended { out.yield(.input(.callEnded(bundleID: app))) } })
        } else {
            console.err("Who uses the microphone can only be seen on a Mac, so this is the calendar alone.\n")
        }

        // The first question to macOS may wait for the owner's answer. The microphone does not.
        let calendar = devices?.calendar, timeZone = library.clock.timeZone
        helpers.append(Task {
            var source: (any CalendarSource)?
            if file == nil { source = await calendar?() }
            while !Task.isCancelled {
                let from = clock.now().addingTimeInterval(-3600), to = clock.now().addingTimeInterval(6 * 3600)
                do {
                    if let file {
                        let found = try ICSCalendar(files: [file], timeZone: timeZone).read(from: from, to: to)
                        for problem in found.problems { out.yield(.note(problem)) }
                        out.yield(.input(.calendar(found.events)))
                    } else if let source {
                        out.yield(.input(.calendar(try await source.events(from: from, to: to))))
                    }
                } catch { out.yield(.note(SafeText.sentence(error))) }
                try? await Task.sleep(for: .seconds(60))
            }
        })
        helpers.append(Task {
            while (try? await Task.sleep(for: .seconds(1))) != nil { out.yield(.input(.tick)) }
        })

        var lookout = Lookout(settings.watching, clock: clock), told = Set<String>()
        for await one in news {
            switch one {
            case .input(let input): for text in lookout.take(input, at: clock.now()) { say(text) }
            // The same fault every minute would bury the rest.
            case .note(let text): if told.insert(text).inserted { say("note: \(SafeText.line(text))") }
            case .end: return
            }
        }
    }
}
