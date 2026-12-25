import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Writing files so that a crash, a full disk or a power cut leaves either the old file or the new one,
/// never half of each. Everything is readable by the owner only: these are private conversations.
public enum SafeFile {
    public static let fileMode: mode_t = 0o600
    public static let folderMode = 0o700

    public static func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: folderMode])
    }

    /// Makes one folder that was not there; false when something of that name already is.
    static func makeNewFolder(_ url: URL) throws -> Bool {
        let (done, code) = call(url) { mkdir($0, mode_t(folderMode)) }
        if done == 0 { return true }
        if code == EEXIST { return false }
        throw FileProblem("cannot make the folder", url, errno: code)
    }

    /// Replaces `url` in one step. The bytes are on the disk before the name points at them.
    public static func write(_ data: Data, to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        let temp = folder.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        let file = try AppendFile(temp, createNew: true)
        do {
            try file.append(data)
            try file.syncAndClose()
            let (done, code) = call(temp, url) { rename($0, $1) }
            guard done == 0 else { throw FileProblem("cannot replace", url, errno: code) }
        } catch {
            _ = call(temp) { unlink($0) }
            throw error
        }
        syncFolder(folder)
    }

    public static func write(_ text: String, to url: URL) throws { try write(Data(text.utf8), to: url) }

    /// Makes a new name in a folder survive a power cut. Best effort: some file systems refuse it.
    static func syncFolder(_ url: URL) {
        let (fd, _) = call(url) { open($0, O_RDONLY | O_CLOEXEC) }
        if fd >= 0 { _ = flush(fd); _ = close(fd) }
    }

    /// Brings what was written onto the disk itself: 0, or the reason why not. On a Mac `fsync` ends in the
    /// drive's own memory, which a power cut empties; only F_FULLFSYNC goes further. A drive that does not
    /// know it gets `fsync`; one that fails has failed, since `fsync` could still say that all is well.
    static func flush(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        while true {
            if fcntl(fd, F_FULLFSYNC) == 0 { return 0 }
            let code = errno
            if code == EINTR { continue }
            if code == ENOTSUP || code == ENOTTY || code == EINVAL { break }
            return code
        }
        #endif
        while fsync(fd) != 0 {
            let code = errno
            if code != EINTR { return code }
        }
        return 0
    }

    /// Locks an open file or folder; false when somebody else has it and `wait` is not set. A disk that has
    /// no locks (some network drives) counts as locked: there `Held` still keeps the parts of this app apart.
    static func lock(_ fd: Int32, _ url: URL, wait: Bool) throws -> Bool {
        while flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            if code == EWOULDBLOCK { return false }
            if code == ENOTSUP || code == EOPNOTSUPP || code == ENOSYS { return true }
            throw FileProblem("cannot lock", url, errno: code)
        }
        return true
    }

    /// Runs `work` while no other part of this app and no other program does so for the same folder.
    static func alone<T>(in folder: URL, _ work: () throws -> T) throws -> T {
        let (fd, code) = call(folder) { open($0, O_RDONLY | O_CLOEXEC) }
        // Without the folder there is nothing to change, and `work` says so itself.
        if fd < 0, code == ENOENT { return try work() }
        guard fd >= 0 else { throw FileProblem("cannot open", folder, errno: code) }
        defer { _ = close(fd) }
        let key = try FileKey(fd, folder)
        _ = try Held.files.take(key, wait: true)
        defer { Held.files.give(key) }
        _ = try lock(fd, folder, wait: true)
        return try work()
    }

    /// A system call on a path: its result, and the reason if it failed, read before anything can change it.
    static func call(_ url: URL, _ work: (UnsafePointer<CChar>) -> Int32) -> (result: Int32, errno: Int32) {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return (-1, EINVAL) }
            let result = work(path)
            return (result, errno)
        }
    }

    static func call(_ a: URL, _ b: URL,
                     _ work: (UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32) -> (result: Int32, errno: Int32) {
        a.withUnsafeFileSystemRepresentation { a in
            b.withUnsafeFileSystemRepresentation { b in
                guard let a, let b else { return (-1, EINVAL) }
                let result = work(a, b)
                return (result, errno)
            }
        }
    }
}

/// Which file or folder it is, whatever name it is reached by.
struct FileKey: Hashable, Sendable {
    private let disk: UInt64, number: UInt64

    init(_ fd: Int32, _ url: URL) throws {
        var info = stat()
        let failed = fstat(fd, &info) != 0, code = errno
        if failed { throw FileProblem("cannot read", url, errno: code) }
        self.init(info)
    }

    /// What stands at this path now; nil when nothing does.
    init?(at url: URL) {
        var info = stat()
        guard SafeFile.call(url, { stat($0, &info) }).result == 0 else { return nil }
        self.init(info)
    }

    private init(_ info: stat) {
        disk = UInt64(truncatingIfNeeded: info.st_dev)
        number = UInt64(truncatingIfNeeded: info.st_ino)
    }
}

/// What the parts of this app have locked. `flock` alone would do on most disks; on one without locks
/// two windows of the same app would still write over each other.
final class Held: @unchecked Sendable {
    static let files = Held()
    private let condition = NSCondition()
    private var owners: [FileKey: pthread_t] = [:]

    /// False when it is taken and `wait` is not set. Waiting for oneself would never end: that is an error.
    func take(_ key: FileKey, wait: Bool) throws -> Bool {
        condition.lock(); defer { condition.unlock() }
        while let owner = owners[key] {
            guard wait else { return false }
            if pthread_equal(owner, pthread_self()) != 0 {
                throw FileProblem(sentence: "a meeting cannot be changed from inside the change of a meeting")
            }
            condition.wait()
        }
        owners[key] = pthread_self()
        return true
    }

    func give(_ key: FileKey) {
        condition.lock(); defer { condition.unlock() }
        owners[key] = nil
        condition.broadcast()
    }
}

/// The system's `open`, for a class that has an `open` of its own.
private func openFile(_ path: UnsafePointer<CChar>, _ flags: Int32, _ mode: mode_t) -> Int32 { open(path, flags, mode) }

/// A file problem with its path and the system's own reason, in one readable sentence.
public struct FileProblem: Error, CustomStringConvertible, LocalizedError {
    public let description: String
    public init(_ what: String, _ url: URL, errno code: Int32 = errno) {
        description = "\(what) \(url.path): \(String(cString: strerror(code)))"
    }
    public init(sentence: String) { description = sentence }
    public var errorDescription: String? { description }
}

/// A file that only grows at its end. Every `append` is handed to the system whole, so a crash of the
/// app loses nothing that was appended; `sync` also protects it from a power cut.
public final class AppendFile: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    private var fd: Int32
    private let held: FileKey?
    /// Replaced in tests, to fill the disk in the middle of a line.
    var systemWrite: (Int32, UnsafeRawPointer, Int) -> Int = { write($0, $1, $2) }

    /// With `onlyWriter` nobody else, here or in another program, can open the file that way until this
    /// one is closed or the program ends. On a disk without locks that holds within this app only.
    public init(_ url: URL, createNew: Bool = false, onlyWriter: Bool = false) throws {
        self.url = url
        (fd, held) = try Self.open(url, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC | (createNew ? O_EXCL : 0), onlyWriter)
        // A new name in the folder has to survive a power cut too. `write` sees to its own.
        if !createNew, try size() == 0 { SafeFile.syncFolder(url.deletingLastPathComponent()) }
    }

    private static func open(_ url: URL, _ flags: Int32, _ onlyWriter: Bool) throws -> (Int32, FileKey?) {
        while true {
            let (fd, code) = SafeFile.call(url) { openFile($0, flags, SafeFile.fileMode) }
            guard fd >= 0 else { throw FileProblem("cannot open", url, errno: code) }
            guard onlyWriter else { return (fd, nil) }
            do {
                let key = try FileKey(fd, url)
                guard try SafeFile.lock(fd, url, wait: false), try Held.files.take(key, wait: false) else {
                    throw FileProblem(sentence: "\(url.path) is being written right now, by this app or another program")
                }
                // Between opening and locking, somebody may have put a new file in its place. Then this is
                // the lock of a file that is gone, and what is written to it would be too: open the new one.
                if FileKey(at: url) == key { return (fd, key) }
                Held.files.give(key)
            } catch {
                _ = close(fd)
                throw error
            }
            _ = close(fd)
        }
    }

    deinit { _ = end() }

    /// Closes without waiting for the disk.
    func letGo() {
        lock.lock(); defer { lock.unlock() }
        _ = end()
    }

    /// 0, or the reason why closing failed.
    private func end() -> Int32 {
        guard fd >= 0 else { return 0 }
        let failed = close(fd) != 0, code = errno
        fd = -1
        if let held { Held.files.give(held) }
        return failed ? code : 0
    }

    public func append(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { throw FileProblem(sentence: "\(url.path) is already closed") }
        let before = try size()
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var done = 0
            while done < raw.count {
                let n = systemWrite(fd, raw.baseAddress! + done, raw.count - done)
                let code = n == 0 ? ENOSPC : errno
                if n < 0, code == EINTR { continue }
                if n <= 0 {
                    // Half a line must not stay: the next one would be written behind it and spoil both.
                    if done > 0, cut(to: before) != 0 { _ = end() }
                    throw FileProblem("cannot write to", url, errno: code)
                }
                done += n
            }
        }
    }

    public func sync() throws {
        lock.lock(); defer { lock.unlock() }
        if fd >= 0 { try flushed() }
    }

    public func syncAndClose() throws {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return }
        try flushed()
        let code = end()
        if code != 0, code != EINTR { throw FileProblem("cannot save", url, errno: code) }
    }

    /// Cuts off what stands behind the last line end: a line that a crash left half written.
    func dropTornLine() throws {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return }
        let size = try size()
        var end = size, keep: off_t = 0
        var piece = [UInt8](repeating: 0, count: 64 * 1024)
        while end > 0 {
            let want = min(piece.count, Int(end))
            try read(&piece, want, at: end - off_t(want))
            if let i = piece[..<want].lastIndex(of: UInt8(ascii: "\n")) { keep = end - off_t(want - i - 1); break }
            end -= off_t(want)
        }
        guard keep < size else { return }
        let code = cut(to: keep)
        if code != 0 { throw FileProblem("cannot repair", url, errno: code) }
        try flushed()
    }

    /// Fills the first `count` bytes of `piece`. The system may hand them over in parts.
    private func read(_ piece: inout [UInt8], _ count: Int, at start: off_t) throws {
        var done = 0
        while done < count {
            let got = piece.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + done, count - done, start + off_t(done)) }
            let code = got == 0 ? EIO : errno
            if got < 0, code == EINTR { continue }
            if got <= 0 { throw FileProblem("cannot read", url, errno: code) }
            done += got
        }
    }

    /// 0, or the reason why the file could not be made shorter.
    private func cut(to length: off_t) -> Int32 {
        while ftruncate(fd, length) != 0 {
            let code = errno
            if code != EINTR { return code }
        }
        return 0
    }

    private func flushed() throws {
        let code = SafeFile.flush(fd)
        if code != 0 { throw FileProblem("cannot save", url, errno: code) }
    }

    private func size() throws -> off_t {
        var info = stat()
        let failed = fstat(fd, &info) != 0, code = errno
        if failed { throw FileProblem("cannot read", url, errno: code) }
        return info.st_size
    }
}
