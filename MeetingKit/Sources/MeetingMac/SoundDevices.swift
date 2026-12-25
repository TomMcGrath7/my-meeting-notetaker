#if os(macOS)
// The tap and its private device are written after Anarlog's `tools/meeting-capture` (`CallAudio.swift`), commit
// 3756b2a4c7c2dc6d374704cf06a67b8f9d77d8c8, and how to recognise a microphone that delivers raw sound after
// Meeting Transcriber (`MicRawArrayDetector.swift`, commit 03b7dd5fe81f76790cc6c9df60718df371d350a9).
// MIT, see MeetingKit/THIRD_PARTY.md.

import AVFoundation
import CoreAudio
import Foundation
import MeetingKit

public extension CallSound {
    convenience init() { self.init(.thisMac) }
}

extension Machine {
    static let thisMac = Machine(
        microphone: openMicrophone, systemSound: openSystemSound,
        mustAskForMicrophone: { Permission.microphone.state == .notAsked },
        askForMicrophone: { await Permission.microphone.request() == .granted },
        othersPlay: othersArePlaying,
        systemSoundIsProven: { Permission.systemSound.state == .granted },
        rememberSystemSound: { Permission.rememberSystemSound() },
        now: { AVAudioTime.seconds(forHostTime: mach_absolute_time()) },
        after: { seconds, queue, work in
            if seconds > 0 {
                queue.asyncAfter(deadline: .now() + seconds, execute: work)
            } else {
                queue.async(execute: work)
            }
        })
}

// MARK: - The two devices

/// The microphone that is chosen in System Settings. It is read as it is, without Apple's voice processing,
/// which makes everything else on the Mac quieter; the echo of the other side is dealt with in the core.
@Sendable
private func openMicrophone(io: DispatchQueue, hear: @escaping (Sound) -> Void,
                            control: DispatchQueue, changed: @escaping (DeviceChange) -> Void) throws -> OpenedDevice {
    func chosen() -> AudioObjectID? {
        HAL.read(HAL.system, kAudioHardwarePropertyDefaultInputDevice, as: AudioObjectID(0))
    }
    guard let device = chosen(), device != kAudioObjectUnknown else {
        throw FileProblem(sentence: "This Mac has no microphone. Connect one or a headset.")
    }
    let name = HAL.text(device, kAudioObjectPropertyName) ?? "unknown"
    // A headset that is just leaving can still be the chosen one; asking it for sound may hang.
    guard HAL.isOn(device, kAudioDevicePropertyDeviceIsAlive), HAL.hasInput(device),
          let now = HAL.read(device, kAudioDevicePropertyNominalSampleRate, as: Float64(0)), now > 0 else {
        throw FileProblem(sentence: "The microphone (\(name)) is not ready.")
    }
    // macOS turns what a microphone delivers into these numbers, unless a program has asked for something else.
    if let stream = HAL.list(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)?.first,
       let format = HAL.read(stream, kAudioStreamPropertyVirtualFormat, as: AudioStreamBasicDescription()),
       !isPlainFloat(format) {
        throw FileProblem(sentence: "The microphone (\(name)) delivers its sound in a format this app does not know.")
    }
    let rate = Locked(now)
    // Another program can change it to three raw channels at any time, so those are counted at every delivery.
    let transport = HAL.read(device, kAudioDevicePropertyTransportType, as: UInt32(0))
    let isBuiltIn = transport == kAudioDeviceTransportTypeBuiltIn
    let failed = "The microphone (\(name)) could not be opened"
    let close = try openReader(device, failed, io: io) { samples, channels, time in
        hear(Sound(samples: samples, rate: rate.use { $0 }, time: time, isRawArray: isBuiltIn && channels == 3))
    }
    func takeRate() {
        if let new = HAL.read(device, kAudioDevicePropertyNominalSampleRate, as: Float64(0)), new > 0 {
            rate.use { $0 = new }
        }
    }
    let watches = [
        PropertyWatch(HAL.system, kAudioHardwarePropertyDefaultInputDevice, on: control) {
            if chosen() != device { changed(.another) }
        },
        PropertyWatch(HAL.system, kAudioHardwarePropertyServiceRestarted, on: control) { changed(.another) },
        // A Bluetooth headset changes its rate when its microphone is opened, and back when it is closed.
        // Opening it again for that would go round in circles, so only the number is taken over.
        PropertyWatch(device, kAudioDevicePropertyNominalSampleRate, on: control) { takeRate() },
    ]
    // They may have changed while we were not watching yet.
    takeRate()
    if chosen() != device { changed(.another) }
    return OpenedDevice(name: name) { withExtendedLifetime(watches) { close() } }
}

/// Everything the Mac plays, except this app.
@Sendable
private func openSystemSound(io: DispatchQueue, hear: @escaping (Sound) -> Void,
                             control: DispatchQueue, changed: @escaping (DeviceChange) -> Void) throws -> OpenedDevice {
    try openTap(withThisApp: false, io: io, hear: hear, control: control, changed: changed)
}

/// A tap on the sound that programs play, inside a private device of its own. That device holds only the tap
/// and no loudspeaker, so nothing is pulled out from under it when the owner changes to a headset.
private func openTap(withThisApp: Bool, io: DispatchQueue, hear: @escaping (Sound) -> Void,
                     control: DispatchQueue, changed: @escaping (DeviceChange) -> Void) throws -> OpenedDevice {
    func loudspeaker() -> AudioObjectID? {
        HAL.read(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, as: AudioObjectID(0))
    }
    let output = loudspeaker()
    let failed = "The Mac's sound could not be tapped"
    let id = UUID()
    func wish(leavingOut program: AudioObjectID?) -> CATapDescription {
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: program.map { [$0] } ?? [])
        description.uuid = id
        description.name = "Meeting notes"
        description.isPrivate = true
        description.muteBehavior = CATapMuteBehavior.unmuted
        return description
    }
    let own = withThisApp ? nil : HAL.thisApp()
    var tap = AudioObjectID(kAudioObjectUnknown)
    try check(AudioHardwareCreateProcessTap(wish(leavingOut: own), &tap), failed)
    let madeTap = tap
    var device = AudioObjectID(kAudioObjectUnknown)
    do {
        guard let format = HAL.read(madeTap, kAudioTapPropertyFormat, as: AudioStreamBasicDescription()),
              isPlainFloat(format) else {
            throw FileProblem(sentence: "The Mac's sound comes in a format this app does not know.")
        }
        let parts: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Meeting notes",
            kAudioAggregateDeviceUIDKey: "meetingkit.\(id.uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: id.uuidString, kAudioSubTapDriftCompensationKey: true]
            ],
        ]
        try check(AudioHardwareCreateAggregateDevice(parts as CFDictionary, &device), failed)
        let madeDevice = device
        let close = try openReader(madeDevice, failed, io: io) { samples, _, time in
            hear(Sound(samples: samples, rate: format.mSampleRate, time: time))
        }
        // Core Audio may know this app only since it opened or played something, so from now on or later. A running
        // tap can be changed. All of this happens on `control`.
        let isSettled = Locked(withThisApp || own != nil)
        func leaveThisAppOut() {
            guard !isSettled.use({ $0 }), let known = HAL.thisApp() else { return }
            isSettled.use { $0 = true }
            var better = wish(leavingOut: known)
            var address = HAL.property(kAudioTapPropertyDescription)
            let status = withUnsafeMutablePointer(to: &better) {
                AudioObjectSetPropertyData(madeTap, &address, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), $0)
            }
            if status != noErr { changed(.another) }   // opened again, it is left out from the start
        }
        func isAsItWas() -> Bool {
            guard let new = HAL.read(madeTap, kAudioTapPropertyFormat, as: AudioStreamBasicDescription()) else {
                return false
            }
            return isPlainFloat(new) && new.mSampleRate == format.mSampleRate
        }
        var watches = [
            PropertyWatch(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, on: control) {
                // The tap takes the rate of the loudspeaker, and this may be told before the new rate is.
                if !isAsItWas() { changed(.newRate) } else if loudspeaker() != output { changed(.another) }
            },
            PropertyWatch(HAL.system, kAudioHardwarePropertyServiceRestarted, on: control) { changed(.another) },
            PropertyWatch(HAL.system, kAudioHardwarePropertyProcessObjectList, on: control) { leaveThisAppOut() },
            PropertyWatch(madeTap, kAudioTapPropertyFormat, on: control) { if !isAsItWas() { changed(.newRate) } },
        ]
        // They may have changed while we were not watching yet.
        leaveThisAppOut()
        if loudspeaker() != output { changed(.another) }
        if !isAsItWas() { changed(.newRate) }
        return OpenedDevice(name: "the Mac's sound") {
            watches.removeAll()   // while the tap is still there to be asked
            close()
            _ = AudioHardwareDestroyAggregateDevice(madeDevice)
            _ = AudioHardwareDestroyProcessTap(madeTap)
        }
    } catch {
        if device != kAudioObjectUnknown { _ = AudioHardwareDestroyAggregateDevice(device) }
        _ = AudioHardwareDestroyProcessTap(madeTap)
        throw error
    }
}

/// Lets a device deliver to `io` (samples of one channel, how many channels there were, the time of the first
/// sample) and returns what ends that. After it nothing more arrives.
///
/// Core Audio waits for its callback, and one that takes too long costs the next piece of sound. So it only makes
/// a copy and puts that in line on `io`, where all the work is done, in the same order. Both ask the system for a
/// little memory. A ring of a fixed size would not, but it needs atomic numbers, which Swift has only from macOS 15 on.
private func openReader(_ device: AudioObjectID, _ failed: String, io: DispatchQueue,
                        hear: @escaping ([Float], Int, Double) -> Void) throws -> () -> Void {
    let callback = DispatchQueue(label: "meetingkit.sound.callback", qos: .userInteractive)
    var made: AudioDeviceIOProcID?
    try check(AudioDeviceCreateIOProcIDWithBlock(&made, device, callback) { _, sound, time, _, _ in
        let stamp = time.pointee
        guard stamp.mFlags.contains(.hostTimeValid) else { return }
        let (samples, channels) = oneChannel(sound)
        if samples.isEmpty { return }
        io.async { hear(samples, channels, AVAudioTime.seconds(forHostTime: stamp.mHostTime)) }
    }, failed)
    guard let reader = made else { throw FileProblem(sentence: "\(failed).") }
    do { try check(AudioDeviceStart(device, reader), failed) } catch {
        _ = AudioDeviceDestroyIOProcID(device, reader)
        throw error
    }
    return {
        _ = AudioDeviceStop(device, reader)
        _ = AudioDeviceDestroyIOProcID(device, reader)
        // A last delivery may still be on its way: first to the line, then in it.
        callback.sync {}
        io.sync {}
    }
}

private func isPlainFloat(_ format: AudioStreamBasicDescription) -> Bool {
    format.mFormatID == kAudioFormatLinearPCM && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        && format.mBitsPerChannel == 32 && format.mSampleRate > 0
}

/// One channel out of what a device delivers, as a copy: the memory belongs to Core Audio. And how many there
/// were, in all its streams. Each stream has a buffer of its own; one that is switched off has no memory.
func oneChannel(_ list: UnsafePointer<AudioBufferList>) -> (samples: [Float], channels: Int) {
    func samples(_ buffer: AudioBuffer) -> UnsafeBufferPointer<Float>? {
        guard let data = buffer.mData, buffer.mDataByteSize > 0 else { return nil }
        return UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self),
                                   count: Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
    }
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
    let channels = buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    if channels == 2, buffers.count == 2, let left = samples(buffers[0]), let right = samples(buffers[1]) {
        return (mixed(left, channels: 1, second: right), channels)
    }
    guard let buffer = buffers.first(where: { $0.mData != nil && $0.mDataByteSize > 0 }),
          let first = samples(buffer) else { return ([], 0) }
    return (mixed(first, channels: max(1, Int(buffer.mNumberChannels)), second: nil), channels)
}

/// Whether a program other than this one plays something, be it silence.
@Sendable
private func othersArePlaying() -> Bool {
    let own = HAL.thisApp()
    return (HAL.list(HAL.system, kAudioHardwarePropertyProcessObjectList) ?? []).contains {
        $0 != own && HAL.isOn($0, kAudioProcessPropertyIsRunningOutput)
    }
}

// MARK: - Trying out the permission

/// The only way to learn whether system sound may be recorded: play a short sound and listen for it. Doing so
/// for the first time also makes macOS ask. May take seconds, so never on the main thread.
/// Nil when it could not be tried.
func systemSoundIsHeard() -> Bool? {
    let heard = Locked(false)
    let io = DispatchQueue(label: "meetingkit.sound.test")
    let control = DispatchQueue(label: "meetingkit.sound.test.control")
    guard let tap = try? openTap(withThisApp: true, io: io, hear: { sound in
        if sound.samples.contains(where: { $0 != 0 }) { heard.use { $0 = true } }
    }, control: control, changed: { _ in }) else { return nil }
    defer { tap.close() }
    let tick = URL(fileURLWithPath: "/System/Library/Sounds/Tink.aiff")
    guard let player = try? AVAudioPlayer(contentsOf: tick), player.play() else { return nil }
    return withExtendedLifetime(player) {
        for _ in 0..<30 {
            if heard.use({ $0 }) { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }
}
#endif
