// What the files in this folder share: values that several threads use, handing news to more than one listener,
// and asking Core Audio for a property or watching one.

import Foundation
import MeetingKit
#if os(macOS)
import CoreAudio
#endif

/// A value that several threads use.
/// Safe to share: the value is only reached with the lock held.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }

    func use<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

/// Hands news to every listener; an `AsyncStream` by itself serves only one.
final class Broadcast<Value: Sendable>: Sendable {
    private struct State {
        var listeners: [UUID: AsyncStream<Value>.Continuation] = [:]
        var kept: [Value] = []
    }
    private let state = Locked(State())
    private let keeping: Int

    /// `keeping`: how many of the latest values somebody who starts to listen later still gets.
    init(keeping: Int) { self.keeping = keeping }

    deinit {
        // Taken out first: ending a listener must not happen with the lock held.
        let listeners = state.use { $0.listeners }
        listeners.values.forEach { $0.finish() }
    }

    func listen() -> AsyncStream<Value> {
        let (stream, listener) = AsyncStream<Value>.makeStream()
        let id = UUID()
        listener.onTermination = { [weak self] _ in self?.state.use { $0.listeners[id] = nil } }
        state.use {
            $0.kept.forEach { listener.yield($0) }
            $0.listeners[id] = listener
        }
        return stream
    }

    func send(_ value: Value) {
        let listeners = state.use {
            $0.kept = Array(($0.kept + [value]).suffix(keeping))
            return $0.listeners
        }
        // Without the lock: a listener that is just being cancelled holds a lock that `yield` needs, and
        // wants this one to leave.
        listeners.values.forEach { $0.yield(value) }
    }

    func forget() { state.use { $0.kept = [] } }
}

/// An error number of Core Audio the way people search for it: '!obj' when it spells four letters.
func errorCode(_ status: Int32) -> String {
    let bits = UInt32(bitPattern: status)
    let letters = [24, 16, 8, 0].map { UInt8((bits >> UInt32($0)) & 0xff) }
    guard letters.allSatisfy({ (32...126).contains($0) }) else { return "error \(status)" }
    return "error '\(String(decoding: letters, as: UTF8.self))'"
}

#if os(macOS)
// MARK: - Core Audio

/// Questions to Core Audio. A device can vanish between two questions, so every answer is optional.
enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func property(_ selector: AudioObjectPropertySelector,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    /// One plain value: a number, an id or a C struct. `start` only says which type is expected.
    static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, as start: T) -> T? {
        var address = property(selector)
        var value = start
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }

    static func isOn(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        (read(object, selector, as: UInt32(0)) ?? 0) != 0
    }

    /// A text. Core Audio hands it over for us to release, which `takeRetainedValue` does.
    static func text(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        let empty: Unmanaged<CFString>? = nil
        guard let answer = read(object, selector, as: empty), let held = answer else { return nil }
        let text = held.takeRetainedValue() as String
        return text.isEmpty ? nil : text
    }

    static func list(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                     _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
        var address = property(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr else { return nil }
        let one = MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / one)
        if ids.isEmpty { return [] }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return nil }
        return Array(ids.prefix(Int(size) / one))   // the list may have become shorter in between
    }

    /// Whether the device can record at all: a loudspeaker has no input streams, and a headset that is
    /// just connecting or leaving has none for a moment.
    static func hasInput(_ device: AudioObjectID) -> Bool {
        !(list(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput) ?? []).isEmpty
    }

    /// Core Audio's object for this app; nil when it does not know the app yet.
    static func thisApp() -> AudioObjectID? {
        var address = property(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, UInt32(MemoryLayout<pid_t>.size), &pid,
                                         &size, &object) == noErr,
              object != kAudioObjectUnknown else { return nil }
        return object
    }
}

func check(_ status: OSStatus, _ what: String) throws {
    guard status == noErr else { throw FileProblem(sentence: "\(what) (\(errorCode(status))).") }
}

/// Watches one property for as long as this object lives.
final class PropertyWatch {
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let changed: () -> Void
    private var block: AudioObjectPropertyListenerBlock?

    init(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, on queue: DispatchQueue,
         changed: @escaping () -> Void) {
        self.object = object
        self.address = HAL.property(selector)
        self.queue = queue
        self.changed = changed
        // Weak, so that a call that is already on its way when the watch ends does nothing.
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.changed() }
        self.block = block
        // Refused (the device is gone already): the caller's slow poll notices what this cannot.
        _ = AudioObjectAddPropertyListenerBlock(object, &address, queue, block)
    }

    deinit {
        if let block { _ = AudioObjectRemovePropertyListenerBlock(object, &address, queue, block) }
    }
}
#endif
