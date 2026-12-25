import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Held on the folder of a meeting while it is recorded or repaired. The system takes it back when the
/// program ends in whatever way, so nothing is left behind to clean up and a dead app never looks alive.
/// It also keeps two parts of the same program apart.
final class MeetingLock {
    enum Attempt {
        case held(MeetingLock)
        /// Somebody else has it: the meeting is being recorded right now.
        case busy
        /// This disk has no locks (some network drives).
        case unsupported
    }

    private let fd: Int32
    private init(fd: Int32) { self.fd = fd }
    deinit { _ = close(fd) }

    /// Throws when the lock is refused for another reason. That does not mean that nobody has it.
    static func take(_ folder: URL) throws -> Attempt {
        let (fd, code) = SafeFile.call(folder) { open($0, O_RDONLY | O_CLOEXEC) }
        if fd < 0, code == EINTR { return try take(folder) }
        guard fd >= 0 else { throw FileProblem("cannot open", folder, errno: code) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            _ = close(fd)
            if code == EWOULDBLOCK { return .busy }
            if code == ENOTSUP || code == EOPNOTSUPP || code == ENOSYS { return .unsupported }
            throw FileProblem("cannot lock", folder, errno: code)
        }
        return .held(MeetingLock(fd: fd))
    }

    /// Waits a moment (two seconds, as a rule) for somebody else who has the folder, and throws when they
    /// keep it. Nil on a disk without locks.
    static func hold(_ folder: URL, tries: Int = 2000) throws -> MeetingLock? {
        for _ in 0..<tries {
            switch try take(folder) {
            case .held(let lock): return lock
            case .unsupported: return nil
            case .busy: usleep(1000)
            }
        }
        throw FileProblem(sentence: "the new meeting's folder is in use by another program. Start the recording again")
    }
}
