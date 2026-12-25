import Foundation

/// Brings meetings back that the app was still recording when it died. To be run when the app starts;
/// running it again, or while another meeting is being recorded, does no harm.
public enum Recovery {
    public struct Report: Sendable, Equatable {
        public var repaired: [MeetingID] = []
        /// Plain sentences about meetings that could not be repaired. They are tried again next time.
        public var problems: [String] = []
    }

    /// A session that cannot write any more leaves the same behind as an app that died.
    static let sentence = "This recording was not ended properly: the app stopped in the middle of it, or the disk took nothing "
        + "more. The sound is there up to about the last second; the last words of the live transcript may be missing."

    public static func run(_ store: MeetingStore, now: Date) -> Report {
        var report = Report()
        let ids: [MeetingID]
        do { ids = try store.ids() } catch {
            report.problems.append("The meetings cannot be read: \(error.localizedDescription)")
            return report
        }
        for id in ids where (try? store.load(id))?.state == .recording {
            do {
                if try repair(id, in: store, now: now) { report.repaired.append(id) }
            } catch {
                report.problems.append("The recording \"\(id)\" could not be repaired: \(error.localizedDescription)")
            }
        }
        return report
    }

    private static func repair(_ id: MeetingID, in store: MeetingStore, now: Date) throws -> Bool {
        let files = try store.files(id)
        let lock = try MeetingLock.take(files.folder)
        switch lock {
        case .busy: return false
        // Without locks the files themselves show the life: a recording grows every second.
        case .unsupported: if grewLately(files, now: now) { return false }
        case .held: break
        }
        return try withExtendedLifetime(lock) {
            // Another program may have repaired it between the first look and the lock.
            guard try store.load(id).state == .recording else { return false }

            var seconds = 0.0, problems = [sentence]
            for channel in AudioChannel.allCases where FileManager.default.fileExists(atPath: files.audio(channel).path) {
                do {
                    seconds = max(seconds, Double(try WAVReader.repair(files.audio(channel))) / Double(AudioBlock.sampleRate))
                } catch { problems.append("One side of the sound could not be repaired: \(error.localizedDescription)") }
            }
            if seconds == 0 { problems.append("This recording holds no sound.") }

            do {
                try MeetingStore.dropTornLine(files.transcript)
                if seconds == 0 { seconds = try store.transcript(id).map(\.end).max() ?? 0 } else { _ = try store.transcript(id) }
            } catch { problems.append("The live transcript is damaged: \(error.localizedDescription)") }

            func note(_ meeting: inout Meeting) {
                for p in problems where !meeting.problems.contains(p) { meeting.problems.append(p) }
            }
            // The readable text first: once the state is changed nobody comes back for it.
            try store.update(id, note)
            try? store.writeTranscriptText(id)
            try store.update(id) { meeting in
                meeting.end = meeting.start.addingTimeInterval(seconds.rounded())
                meeting.state = .recorded
            }
            return true
        }
    }

    /// The first moment counts too, when there are the facts and no sound yet.
    static func grewLately(_ files: MeetingFiles, now: Date) -> Bool {
        ([files.facts, files.transcript] + AudioChannel.allCases.map { files.audio($0) }).contains { file in
            let about = try? FileManager.default.attributesOfItem(atPath: file.path)
            guard let changed = about?[.modificationDate] as? Date else { return false }
            return isFresh(changed, now: now)
        }
    }

    /// A network drive has a clock of its own, which may be ahead of this one: a file from the near future
    /// is growing. One from days ahead was dated by a clock that was wrong.
    static func isFresh(_ changed: Date, now: Date) -> Bool {
        (-86_400..<120).contains(now.timeIntervalSince(changed))
    }
}
