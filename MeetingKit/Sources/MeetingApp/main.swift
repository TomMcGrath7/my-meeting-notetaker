// The menu bar app: see `AppDelegate`. Build it with scripts/build_meetings_app.sh.
#if os(macOS)
import AppKit

// Without a bundle it would have the permissions of the terminal it was started in, and might record silence.
guard let id = Bundle.main.bundleIdentifier else {
    print("Build the app with scripts/build_meetings_app.sh, then start it with: open build/Meetings.app")
    exit(1)
}
// Two copies would both ask and both record. macOS prevents that only for apps that are opened the usual way.
let me = ProcessInfo.processInfo.processIdentifier
let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
    .filter { !$0.isTerminated }.map(\.processIdentifier).filter { $0 > 0 && $0 != me }
// The other one may be about to end: for the last words of a call it takes half a minute.
let patience = Date() + 60
while others.contains(where: { kill($0, 0) == 0 }) {
    guard Date() < patience else {
        print("Meetings is running already: look for it in the menu bar.")
        exit(0)
    }
    Thread.sleep(forTimeInterval: 0.25)
}
MainActor.assumeIsolated {
    NSApplication.shared.setActivationPolicy(.accessory)
    NSApplication.shared.delegate = AppDelegate.shared
    NSApplication.shared.run()
}
#else
print("MeetingApp runs on a Mac only. On this machine use the `meetings` command.")
#endif
