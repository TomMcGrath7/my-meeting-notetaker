// The menu bar app: see `AppDelegate`. Build it with scripts/build_meetings_app.sh.
#if os(macOS)
import AppKit

// Without a bundle it would have the permissions of the terminal it was started in, and might record silence.
guard Bundle.main.bundleIdentifier != nil else {
    print("Build the app with scripts/build_meetings_app.sh, then start it with: open build/Meetings.app")
    exit(1)
}
guard OnlyCopy.begin() else {
    print("Meetings is running already: look for it in the menu bar.")
    exit(0)
}
MainActor.assumeIsolated {
    NSApplication.shared.setActivationPolicy(.accessory)
    NSApplication.shared.delegate = AppDelegate.shared
    NSApplication.shared.run()
}
#else
print("MeetingApp runs on a Mac only. On this machine use the `meetings` command.")
#endif
