import MeetingKit

/// The parts of a Mac that `meetings watch` and `meetings record` need. `main.swift` hands them in, so that this
/// module builds and is tested everywhere.
public struct Devices: Sendable {
    /// A new source for one recording: the microphone and everything the Mac plays.
    public var sound: @Sendable () async -> any AudioSource
    /// Who uses the microphone, and the apps whose call is over although they keep it.
    public var microphone: @Sendable () -> (use: any MicUseSource, endedCalls: AsyncStream<String>)
    /// Asks for the permission first when that is still possible.
    public var calendar: @Sendable () async -> any CalendarSource

    public init(sound: @escaping @Sendable () async -> any AudioSource,
                microphone: @escaping @Sendable () -> (use: any MicUseSource, endedCalls: AsyncStream<String>),
                calendar: @escaping @Sendable () async -> any CalendarSource) {
        self.sound = sound
        self.microphone = microphone
        self.calendar = calendar
    }
}
