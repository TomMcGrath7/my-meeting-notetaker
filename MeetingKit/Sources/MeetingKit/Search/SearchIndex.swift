import CSQLite
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Finds words in all meetings. It keeps a copy of the text in one SQLite file in a cache folder. The copy
/// is worth nothing by itself: deleted, damaged or made by an older version, it is built anew from the
/// meetings. Every search first catches up with what changed on disk, so there is nothing to keep in step.
public actor SearchIndex {
    /// Raise it whenever what is stored changes; an index with another number is thrown away.
    static let version = 1

    private let store: MeetingStore
    private let file: URL
    private let patience: Double
    private var open: (db: SQLite, inode: UInt64)?

    /// `patience`: how many seconds to wait for another program that is working on the same index.
    public init(store: MeetingStore, file: URL, patience: Double = 60) {
        self.store = store
        self.file = file
        self.patience = patience
    }

    /// One file per folder of meetings: in `MEETINGS_CACHE` when set, else where the system keeps caches.
    public static func defaultFile(for root: URL, _ environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var folder: URL
        if let set = environment["MEETINGS_CACHE"], !set.isEmpty {
            folder = URL(fileURLWithPath: (set as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            #if os(macOS)
            folder = home.appendingPathComponent("Library/Caches", isDirectory: true)
            #else
            folder = environment["XDG_CACHE_HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
                ?? home.appendingPathComponent(".cache", isDirectory: true)
            #endif
            folder.appendPathComponent("MeetingKit", isDirectory: true)
        }
        return folder.appendingPathComponent("search-\(shortSum(root.standardizedFileURL.path.utf8)).sqlite")
    }

    // MARK: what callers use

    public struct Update: Equatable, Sendable {
        public var indexed = 0
        public var removed = 0
        /// How many meetings can be searched now.
        public var meetings = 0
        /// Plain sentences about what cannot be searched, and why.
        public var problems: [String] = []
        public init() {}
    }

    /// Catches up with the folder of meetings.
    @discardableResult
    public func update() async throws -> Update { try await use { db, update in try update ?? self.halfWay(db) } }

    public func search(_ query: SearchQuery) async throws -> SearchResults {
        try await use { db, update in
            var out = SearchResults()
            if let db { out = try self.find(query, db) }
            out.problems = try (update ?? self.halfWay(db)).problems
            return out
        }
    }

    /// What can be searched while another program works on the index.
    private func halfWay(_ db: SQLite?) throws -> Update {
        var now = try standing(db)
        let all = try store.ids().count
        now.problems.insert("Another program is working on the search index, which holds \(now.meetings) of \(all) meetings so far. Some text may be missing.", at: 0)
        return now
    }

    // MARK: one at a time

    /// Opens the index, brings it up to date and calls `work`. Only one program at a time does this: the
    /// second waits for the first and then finds most of the work done. After `patience` it goes on with
    /// what is there, and `work` gets no update, and no index either when there is none to read yet.
    private func use<T: Sendable>(_ work: (SQLite?, Update?) throws -> T) async throws -> T {
        do {
            let lock = try Self.reaching {
                try SafeFile.makeFolder(file.deletingLastPathComponent())
                return try FileLock(file.appendingPathExtension("lock"))
            }
            var waited = 0.0
            while !lock.tryLock(LOCK_EX) {
                if waited >= patience {
                    // The other program throws nothing away while this lock is held, and what it is throwing away is not read.
                    let reading = try reader()
                    guard reading.tryLock(LOCK_SH) else { return try work(nil, nil) }
                    return try withExtendedLifetime(reading) {
                        // It may be making the index anew right now: what cannot be read is not there yet.
                        do { return try work(readable(), nil) } catch is SQLiteError { return try work(nil, nil) }
                    }
                }
                try await Task.sleep(for: .milliseconds(20))
                waited += 0.02
            }
            // Released when `lock` goes, and by the system when this program dies.
            return try withExtendedLifetime(lock) {
                do {
                    let db = try opened()
                    return try work(db, catchUp(db))
                } catch let e as SQLiteError where Self.isDamage(e) {
                    open = nil
                    // SQLite makes its helper files by their name. A reader that still had the old index open would
                    // put its own beside the new one, so wait for it. One search takes a moment.
                    let reading = try reader()
                    while !reading.tryLock(LOCK_EX) { usleep(20_000) }
                    let db = try withExtendedLifetime(reading) {
                        for end in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: file.path + end) }
                        return try opened()
                    }
                    return try work(db, catchUp(db))
                }
            }
        } catch let e as SQLiteError {
            let why = e.text.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            throw FileProblem(sentence: "The search index \(file.path) cannot be used: \(why). Free some disk space, or set MEETINGS_CACHE to a folder that can be written.")
        }
    }

    /// Shared by all who read without the first lock, and alone for the one who throws the files away.
    private func reader() throws -> FileLock { try Self.reaching { try FileLock(file.appendingPathExtension("reading")) } }

    /// For the steps before SQLite has the file, so that one sentence covers them all.
    private static func reaching<T>(_ step: () throws -> T) throws -> T {
        do { return try step() } catch { throw SQLiteError(code: SQLITE_CANTOPEN, text: MeetingStore.reason(error)) }
    }

    /// Everything that can mean "this is not my index": a file that is no database, a page with rubbish, a
    /// table that is missing, a file cut short. A full disk or a file that may not be written is not that.
    private static func isDamage(_ e: SQLiteError) -> Bool {
        [SQLITE_ERROR, SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_IOERR].contains(e.code)
    }

    /// The index for somebody who does not have the lock: nothing is made, changed or repaired. Nil when it is
    /// not one of this version, or not finished.
    private func readable() throws -> SQLite? {
        if let open, open.inode == Self.inode(file) { return open.db }
        let db = try SQLite(file, readOnly: true)
        return try db.rows("PRAGMA user_version") { $0.int(0) }.first == Self.version ? db : nil
    }

    private func opened() throws -> SQLite {
        // Somebody may have deleted the file while it was open here.
        if let open, open.inode == Self.inode(file) { return open.db }
        open = nil
        // Made here, so that only the owner can read it: SQLite would let everybody.
        _ = try Self.reaching { try AppendFile(file) }
        let db = try SQLite(file)
        // Others can read while one writes.
        try db.run("PRAGMA journal_mode = WAL")
        try db.run("PRAGMA synchronous = NORMAL")
        // A deleted meeting must not live on in the empty places of this file.
        try db.run("PRAGMA secure_delete = ON")
        let version = try db.rows("PRAGMA user_version") { $0.int(0) }.first
        if version == 0 {
            try db.together {
                try db.run("CREATE TABLE meeting(n INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, stamp TEXT NOT NULL, title TEXT NOT NULL, "
                    + "start REAL NOT NULL, app TEXT NOT NULL, people TEXT NOT NULL, problem TEXT NOT NULL)")
                // The row number holds the meeting's `n` in its upper bits, so that a meeting is one range of rows.
                try db.run("CREATE VIRTUAL TABLE text USING fts5(body, who, place UNINDEXED, line UNINDEXED, start UNINDEXED, "
                    + "tokenize = 'unicode61 remove_diacritics 2')")
                try db.run("PRAGMA user_version = \(Self.version)")
            }
            // Same reason as above, for the word list. SQLite before 3.42 does not know it.
            try? db.run("INSERT INTO text(text, rank) VALUES('secure-delete', 1)")
        } else if version != Self.version {
            throw SQLiteError(code: SQLITE_CORRUPT, text: "made by another version")
        }
        open = (db, Self.inode(file))
        return db
    }

    // MARK: catching up

    /// Everything about a file that changes when its content does.
    private static func stamp(_ url: URL) -> String {
        var s = stat()
        guard stat(url.path, &s) == 0 else { return "-" }
        #if canImport(Darwin)
        let time = s.st_mtimespec
        #else
        let time = s.st_mtim
        #endif
        return "\(s.st_size).\(time.tv_sec).\(time.tv_nsec).\(s.st_ino)"
    }

    private static func inode(_ url: URL) -> UInt64 {
        var s = stat()
        return stat(url.path, &s) == 0 ? UInt64(s.st_ino) : 0
    }

    private func catchUp(_ db: SQLite) throws -> Update {
        var known: [String: (n: Int, stamp: String)] = [:]
        try db.each("SELECT id, n, stamp FROM meeting", []) { known[$0.text(0)] = ($0.int(1), $0.text(2)) }
        var changed: [(id: MeetingID, stamp: String)] = []
        for id in try store.ids() {
            let files = try store.files(id)
            // Taken before the files are read: what changes while they are is then seen the next time.
            let facts = Self.stamp(files.facts)
            if facts == "-" { continue }  // Not a meeting, or not one yet.
            let stamp = [facts, Self.stamp(files.transcript), Self.stamp(files.summary), Self.stamp(files.notes)].joined(separator: " ")
            if known.removeValue(forKey: id.rawValue)?.stamp != stamp { changed.append((id, stamp)) }
        }
        var out = Update()
        out.indexed = changed.count
        out.removed = known.count
        // What is left in `known` is gone from the disk, or was renamed.
        if !known.isEmpty {
            try db.together { for (_, old) in known { try Self.remove(old.n, db) } }
            try db.run("PRAGMA wal_checkpoint(TRUNCATE)")
        }
        // In small steps, so that a first run that is stopped half way was not for nothing.
        var rest = changed[...]
        while !rest.isEmpty {
            let now = rest.prefix(100)
            rest = rest.dropFirst(100)
            try db.together { for (id, stamp) in now { try add(id, stamp, db) } }
        }
        let standing = try standing(db)
        out.meetings = standing.meetings
        out.problems = standing.problems
        return out
    }

    private func standing(_ db: SQLite?) throws -> Update {
        var out = Update()
        guard let db else { return out }
        out.meetings = try db.rows("SELECT count(*) FROM meeting") { $0.int(0) }.first ?? 0
        out.problems = try db.rows("SELECT problem FROM meeting WHERE problem != '' ORDER BY id DESC") { $0.text(0) }
        return out
    }

    private static func rowRange(_ n: Int) -> (first: Int, last: Int) { (n << 24, (n + 1) << 24 - 1) }

    private static func remove(_ n: Int, _ db: SQLite) throws {
        let rows = rowRange(n)
        try db.run("DELETE FROM text WHERE rowid BETWEEN ? AND ?", .int(rows.first), .int(rows.last))
        try db.run("DELETE FROM meeting WHERE n = ?", .int(n))
    }

    private func add(_ id: MeetingID, _ stamp: String, _ db: SQLite) throws {
        if let old = try db.rows("SELECT n FROM meeting WHERE id = ?", [.text(id.rawValue)], { $0.int(0) }).first {
            try Self.remove(old, db)
        }
        let n = 1 + (try db.rows("SELECT coalesce(max(n), 0) FROM meeting") { $0.int(0) }.first ?? 0)
        var row = Self.rowRange(n).first
        func put(_ place: SearchHit.Place, _ body: String, line: TranscriptLine? = nil) throws {
            let body = one(body)
            if body.isEmpty { return }
            try db.run("INSERT INTO text(rowid, body, who, place, line, start) VALUES(?, ?, ?, ?, ?, ?)", .int(row), .text(body),
                       .text(line.map { one($0.speaker) } ?? ""), .text(place.rawValue), line.map { .int($0.id) } ?? .null, line.map { .real($0.start) } ?? .null)
            row += 1
        }

        var problems: [String] = []
        var meeting = Meeting(id: id, title: id.rawValue, start: Date(timeIntervalSince1970: 0))
        do { meeting = try store.load(id) } catch { problems.append("\(error)") }
        let files = try store.files(id)
        var speakers: Set<String> = []
        try put(.title, meeting.title)
        try put(.people, meeting.people.map { p in p.name + (p.email.map { " <\($0)>" } ?? "") }.joined(separator: ", "))
        do {
            for line in try store.transcript(id) {
                speakers.insert(line.speaker)
                try put(.transcript, line.text, line: line)
            }
        } catch let e as SQLiteError { throw e } catch { problems.append("\(error)") }
        for (place, url) in [(SearchHit.Place.summary, files.summary), (.notes, files.notes)] {
            do {
                for text in (try store.text(at: url) ?? "").split(whereSeparator: \.isNewline) {
                    // The title is there already, and a remark about a gap is not something that was said.
                    if place == .summary, text.hasPrefix("# ") || text.hasPrefix("> Note:") { continue }
                    try put(place, Self.withoutMarkup(text))
                }
            } catch let e as SQLiteError { throw e } catch { problems.append("\(id): \(url.lastPathComponent) cannot be read: \(error.localizedDescription)") }
        }
        // What could not be read gets no stamp, so that the next search tries again: the reason may be gone without
        // a change to the file, like a permission.
        try db.run("INSERT INTO meeting(n, id, stamp, title, start, app, people, problem) VALUES(?, ?, ?, ?, ?, ?, ?, ?)", .int(n), .text(id.rawValue),
                   .text(problems.isEmpty ? stamp : ""), .text(meeting.title), .real(meeting.start.timeIntervalSince1970), .text(fold(meeting.app ?? "")),
                   .text((meeting.people.map(\.name) + speakers.sorted()).map(fold).joined(separator: "\n")),
                   .text(problems.isEmpty ? "" : "Not searched, or not all of it: " + problems.map(one).joined(separator: " ")))
    }

    private static func withoutMarkup(_ line: Substring) -> String {
        SummaryReply.withoutBullet(String(line.drop { "#> ".contains($0) })).replacingOccurrences(of: "**", with: "")
    }

    // MARK: finding

    private func find(_ query: SearchQuery, _ db: SQLite) throws -> SearchResults {
        let terms = query.terms
        var out = SearchResults()
        if terms.isEmpty { return out }
        let wanted = query.offset + query.limit + 1
        let all = terms.joined(separator: " AND "), any = terms.joined(separator: " OR ")

        var found = Ranked(perMeeting: query.perMeeting)
        // Best: all words in one line, title or paragraph.
        try ranked(all, query, db) { found.add($0, all) }
        // Next: meetings that hold all words, each somewhere else. All of them are ranked, whatever page is asked
        // for: else every page would be cut from another list.
        if terms.count > 1, found.rows.count < wanted {
            var holding: Set<Int>?
            for term in terms where holding?.isEmpty != true {
                let these = Set(try db.rows("SELECT DISTINCT rowid >> 24 FROM text WHERE text MATCH ?", [.text(term)]) { $0.int(0) })
                holding = holding?.intersection(these) ?? these
            }
            let spread = (holding ?? []).subtracting(found.counts.keys)
            if !spread.isEmpty { try ranked(any, query, db) { if spread.contains($0 >> 24) { found.add($0, any) } } }
        }
        // Last: some of the words, and the caller is told.
        if terms.count > 1, found.rows.isEmpty {
            try ranked(any, query, db) { found.add($0, any) }
            out.hasAllWords = found.rows.isEmpty
        }

        out.more = found.rows.count >= wanted
        for (row, match) in found.rows.dropFirst(query.offset).prefix(query.limit) {
            try db.each("""
                SELECT m.id, m.title, m.start, text.place, text.line, text.start, text.who, snippet(text, 0, char(2), char(3), '…', 28)
                FROM text JOIN meeting m ON m.n = text.rowid >> 24 WHERE text MATCH ? AND text.rowid = ?
                """, [.text(match), .int(row)]) { r in
                let place = SearchHit.Place(rawValue: r.text(3)) ?? .transcript, spoken = place == .transcript
                out.hits.append(SearchHit(meeting: MeetingID(r.text(0)), title: r.text(1), start: Date(timeIntervalSince1970: r.real(2)), place: place,
                                          line: spoken ? r.int(4) : nil, time: spoken ? r.real(5) : nil, speaker: spoken ? r.text(6) : nil,
                                          pieces: Self.pieces(r.text(7)), moreInMeeting: max(0, (found.counts[row >> 24] ?? 0) - query.perMeeting)))
            }
        }
        return out
    }

    /// Rows in order of relevance, no more than some of each meeting.
    private struct Ranked {
        let perMeeting: Int
        var rows: [(row: Int, match: String)] = []
        var counts: [Int: Int] = [:]
        mutating func add(_ row: Int, _ match: String) {
            let n = (counts[row >> 24] ?? 0) + 1
            counts[row >> 24] = n
            if n <= perMeeting { rows.append((row, match)) }
        }
    }

    private static let filter = "m.start >= ? AND m.start < ? AND instr(m.people, ?) > 0 AND instr(m.app, ?) > 0"
    private static func values(_ q: SearchQuery) -> [SQLValue] {
        [.real(q.from?.timeIntervalSince1970 ?? -.greatestFiniteMagnitude), .real(q.until?.timeIntervalSince1970 ?? .greatestFiniteMagnitude),
         .text(fold(q.person ?? "")), .text(fold(q.app ?? ""))]
    }

    /// Every row that matches, the best first. No LIMIT: with a common word it would drop whole meetings, and SQLite
    /// has to weigh all rows anyway. Smaller is better: that is how SQLite's bm25 counts. A title weighs more than a sentence, and a new
    /// meeting up to 30 percent more than an old one. New is seen from the newest meeting there is, so that
    /// the same search gives the same order tomorrow.
    private func ranked(_ match: String, _ query: SearchQuery, _ db: SQLite, _ take: (Int) -> Void) throws {
        try db.each("""
            SELECT text.rowid, bm25(text, 1.0, 0.4)
                * CASE text.place WHEN 'title' THEN 3.0 WHEN 'people' THEN 2.0 WHEN 'transcript' THEN 1.0 ELSE 1.5 END
                * (1.0 + 0.3 / (1.0 + ((SELECT max(start) FROM meeting) - m.start) / (60 * 86400.0))) AS score
            FROM text JOIN meeting m ON m.n = text.rowid >> 24
            WHERE text MATCH ? AND \(Self.filter)
            ORDER BY score, text.rowid
            """, [.text(match)] + Self.values(query)) { take($0.int(0)) }
    }

    /// The two marks cannot be in the text: control characters were taken out before it was stored.
    private static func pieces(_ marked: String) -> [SearchHit.Piece] {
        var out: [SearchHit.Piece] = [], text = "", inside = false
        for ch in marked {
            if ch == "\u{2}" || ch == "\u{3}" {
                if !text.isEmpty { out.append(.init(text: text, isMatch: inside)) }
                text = ""
                inside = ch == "\u{2}"
            } else {
                text.append(ch)
            }
        }
        if !text.isEmpty { out.append(.init(text: text, isMatch: inside)) }
        return out
    }
}

/// A lock between programs. It is gone when this object is, or the program.
private final class FileLock {
    private let fd: Int32

    init(_ url: URL) throws {
        fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, SafeFile.fileMode)
        guard fd >= 0 else { throw FileProblem("cannot open", url) }
    }

    deinit { close(fd) }

    func tryLock(_ way: Int32) -> Bool { flock(fd, way | LOCK_NB) == 0 }
}
