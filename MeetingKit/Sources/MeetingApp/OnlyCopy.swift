#if os(macOS)
import Foundation
import MeetingKit

/// Only one copy of the app runs: two would both ask, and both record. macOS sees to that only for apps that are opened
/// the usual way. The lock goes away by itself when the app ends, also when it crashes.
enum OnlyCopy {
    /// Open and locked as long as the app runs. Something in it means that this copy is about to end.
    private static var file: Int32 = -1

    /// False: another copy runs, and stays.
    static func begin() -> Bool {
        let folder = URL.applicationSupportDirectory.appendingPathComponent("Meetings", isDirectory: true)
        try? SafeFile.makeFolder(folder)
        // Not for programs that the app starts: they would keep the lock after its end.
        file = open(folder.appendingPathComponent("running").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        let patience = Date() + 60
        while flock(file, LOCK_EX | LOCK_NB) != 0 {
            // Any other reason: there are no locks here. Then rather two copies than none.
            guard errno == EWOULDBLOCK || errno == EINTR else { return true }
            guard isEnding, Date() < patience else { return false }
            Thread.sleep(forTimeInterval: 0.25)
        }
        _ = ftruncate(file, 0)
        return true
    }

    /// A copy that is started from now on waits for the end of this one: the last words of a call take half a minute.
    static func willEnd() { _ = pwrite(file, "ending", 6, 0) }

    private static var isEnding: Bool {
        var first: UInt8 = 0
        return pread(file, &first, 1, 0) == 1
    }
}
#endif
