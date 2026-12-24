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

    /// Replaces `url` in one step. The bytes are on the disk before the name points at them.
    public static func write(_ data: Data, to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        let temp = folder.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        do {
            let file = try AppendFile(temp, createNew: true)
            try file.append(data)
            try file.syncAndClose()
            guard rename(temp.path, url.path) == 0 else { throw FileProblem("cannot replace", url) }
        } catch {
            unlink(temp.path)
            throw error
        }
        syncFolder(folder)
    }

    public static func write(_ text: String, to url: URL) throws { try write(Data(text.utf8), to: url) }

    /// Makes a new name in a folder survive a power cut. Best effort: some file systems refuse it.
    static func syncFolder(_ url: URL) {
        let fd = open(url.path, O_RDONLY)
        if fd >= 0 { _ = fsync(fd); close(fd) }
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

    public init(_ url: URL, createNew: Bool = false) throws {
        self.url = url
        let flags = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | (createNew ? O_EXCL : 0)
        fd = open(url.path, flags, SafeFile.fileMode)
        guard fd >= 0 else { throw FileProblem("cannot open", url) }
    }

    deinit { if fd >= 0 { close(fd) } }

    public func append(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { throw FileProblem(sentence: "\(url.path) is already closed") }
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var done = 0
            while done < raw.count {
                let n = Self.systemWrite(fd, raw.baseAddress! + done, raw.count - done)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FileProblem("cannot write to", url)
                }
                done += n
            }
        }
    }

    public func sync() throws {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return }
        if fsync(fd) != 0 { throw FileProblem("cannot save", url) }
    }

    public func syncAndClose() throws {
        try sync()
        lock.lock(); defer { lock.unlock() }
        if fd >= 0 { close(fd); fd = -1 }
    }

    private static func systemWrite(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) -> Int {
        #if canImport(Glibc)
        return Glibc.write(fd, p, n)
        #else
        return Darwin.write(fd, p, n)
        #endif
    }
}
