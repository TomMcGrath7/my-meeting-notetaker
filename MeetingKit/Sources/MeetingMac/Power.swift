#if os(macOS)
import AppKit
import Foundation

/// Keeps the Mac awake while it must be, and tells when it sleeps all the same. The screen may always go dark.
///
/// While this object lives, macOS does not slow the app down for having no window in front ("App Nap"); a
/// call would otherwise be noticed late.
///
/// Safe to share between threads: what changes is behind a lock, the rest is set once.
public final class Power: @unchecked Sendable {
    /// `willSleep` comes shortly before: macOS waits for what is done at once, not for what is started then.
    public enum Event: String, Sendable { case willSleep, didWake }

    private let told = Broadcast<Event>(keeping: 0)
    private let awake = Locked<NSObjectProtocol?>(nil)
    private let noNap: NSObjectProtocol
    private let center: NotificationCenter
    private var observers: [NSObjectProtocol] = []

    @MainActor
    public init() {
        // This choice of the two lets the Mac sleep; `.userInitiated` alone would keep it awake for good.
        noNap = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                      reason: "Waiting for calls")
        // Sleep is only told by the workspace's own centre, not by the default one.
        center = NSWorkspace.shared.notificationCenter
        let told = told
        observers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in
                told.send(.willSleep)
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in
                told.send(.didWake)
            },
        ]
    }

    deinit {
        observers.forEach { center.removeObserver($0) }
        letSleep()
        ProcessInfo.processInfo.endActivity(noNap)
    }

    /// Only stops the Mac from falling asleep by itself. A closed lid or the menu still puts it to sleep.
    /// `reason` is shown by `pmset -g assertions`. A second call changes nothing.
    public func keepAwake(_ reason: String) {
        awake.use {
            guard $0 == nil else { return }
            $0 = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                       reason: reason)
        }
    }

    public func letSleep() {
        awake.use {
            if let activity = $0 { ProcessInfo.processInfo.endActivity(activity) }
            $0 = nil
        }
    }

    public var events: AsyncStream<Event> { told.listen() }
}
#endif
