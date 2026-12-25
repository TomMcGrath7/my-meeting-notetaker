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
            let (done, code) = call(url) { new in call(temp) { rename($0, new) }.0 }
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

    /// Brings what was written onto the disk itself. On a Mac `fsync` ends in the drive's own memory,
    /// which a power cut empties; only F_FULLFSYNC goes further, and not every drive knows it.
    static func flush(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        if fcntl(fd, F_FULLFSYNC) == 0 { return 0 }
        #endif
        return fsync(fd)
    }

    /// A system call on a path: its result, and the reason if it failed, read before anything can change it.
    static func call(_ url: URL, _ work: (UnsafePointer<CChar>) -> Int32) -> (result: Int32, errno: Int32) {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return (-1, EINVAL) }
            let result = work(path)
            return (result, errno)
        }
    }
}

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
    /// Replaced in tests, to fill the disk in the middle of a line.
    var systemWrite: (Int32, UnsafeRawPointer, Int) -> Int = { write($0, $1, $2) }

    /// With `onlyWriter` nobody else, here or in another program, can open the file that way until this
    /// one is closed or the program ends. A disk without locks (some network drives) is used without.
    public init(_ url: URL, createNew: Bool = false, onlyWriter: Bool = false) throws {
        self.url = url
        let flags = O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC | (createNew ? O_EXCL : 0)
        let (fd, code) = SafeFile.call(url) { open($0, flags, SafeFile.fileMode) }
        self.fd = fd
        guard fd >= 0 else { throw FileProblem("cannot open", url, errno: code) }
        if onlyWriter, flock(fd, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK {
            throw FileProblem(sentence: "\(url.path) is being written right now, by this app or another program")
        }
        // A new name in the folder has to survive a power cut too. `write` sees to its own.
        if !createNew, try size() == 0 { SafeFile.syncFolder(url.deletingLastPathComponent()) }
    }

    deinit { if fd >= 0 { _ = close(fd) } }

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
                    if done > 0, ftruncate(fd, before) != 0 { _ = close(fd); fd = -1 }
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
        let failed = close(fd) != 0, code = errno
        fd = -1
        if failed, code != EINTR { throw FileProblem("cannot save", url, errno: code) }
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
            let got = pread(fd, &piece, want, end - off_t(want)), code = errno
            guard got == want else { throw FileProblem("cannot read", url, errno: got < 0 ? code : EIO) }
            if let i = piece[..<want].lastIndex(of: UInt8(ascii: "\n")) { keep = end - off_t(want - i - 1); break }
            end -= off_t(want)
        }
        guard keep < size else { return }
        guard ftruncate(fd, keep) == 0 else { throw FileProblem("cannot repair", url) }
        try flushed()
    }

    private func flushed() throws {
        let failed = SafeFile.flush(fd) != 0, code = errno
        if failed { throw FileProblem("cannot save", url, errno: code) }
    }

    private func size() throws -> off_t {
        var info = stat()
        let failed = fstat(fd, &info) != 0, code = errno
        if failed { throw FileProblem("cannot read", url, errno: code) }
        return info.st_size
    }
}
