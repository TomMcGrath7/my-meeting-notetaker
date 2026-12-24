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

    static func take(_ folder: URL) -> Attempt {
        let fd = open(folder.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return .unsupported }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            let taken = errno == EWOULDBLOCK
            _ = close(fd)
            return taken ? .busy : .unsupported
        }
        return .held(MeetingLock(fd: fd))
    }
}
