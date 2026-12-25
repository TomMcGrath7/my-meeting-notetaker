import Foundation
import MeetingKit
import Testing
@testable import MeetingMac

/// A recording from its start to its end, with pretend devices and a pretend clock.
@Suite struct CallSoundTests {
    let mac = PretendMac()
    let heard = Heard()

    // MARK: one channel

    @Test func aSlowMicrophoneIsNotOpenedAgainAndAgain() {
        mac.microphone.opening = 3.2
        let me = heard.capture(.me, on: mac)
        me.begin(after: 0)
        mac.pass(6)
        mac.tell(.me, .another)
        mac.pass(14)
        me.end()
        #expect(mac.opened[.me]?.count == 2)
        #expect(heard.blocks.gaps.count == 1)
        #expect(heard.blocks.last.map { $0.end > 19.9 } == true)
        #expect(heard.said.isEmpty)
    }

    @Test func aHeadsetThatIsSlowToWakeUpGetsMoreTimeWithEveryOpening() {
        mac.microphone.waking = 5
        let me = heard.capture(.me, on: mac)
        me.begin(after: 0)
        mac.pass(14)
        #expect(mac.opened[.me]?.count == 2)
        #expect(heard.blocks.last.map { $0.end > 13.9 } == true)
    }

    @Test func aMicrophoneThatStopsWithoutAWordIsOpenedAgain() {
        let me = heard.capture(.me, on: mac)
        me.begin(after: 0)
        mac.pass(2)
        mac.fallSilent(.me)
        mac.pass(5)
        #expect(mac.opened[.me]?.count == 2)
        #expect(heard.blocks.gaps.count == 1)
        #expect(heard.blocks.wrong() < 0.01)
    }

    @Test func aTapThatIsDeadFromBirthIsOpenedAgain() {
        mac.systemSound.deadOpenings = 1
        let them = heard.capture(.them, on: mac)
        them.begin(after: 0)
        mac.pass(6)
        #expect(mac.opened[.them]?.count == 2)
        #expect(heard.blocks.first.map { $0.start < 5 } == true)
    }

    @Test func aTapIsLeftAloneWhileNothingPlays() {
        mac.systemSound.deadOpenings = 1
        mac.othersPlay = false
        heard.capture(.them, on: mac).begin(after: 0)
        mac.pass(60)
        #expect(mac.opened[.them]?.count == 1)
        #expect(heard.said.isEmpty)
        mac.othersPlay = true   // it was watched over all the time
        mac.pass(5)
        #expect(mac.opened[.them]?.count == 2)
    }

    /// A headset that drops to call quality: until the tap is open again its sound has another rate than it says.
    @Test func aNewRateOfTheTapIsAGapAndNotAWrongPitch() {
        mac.systemSound.rate = 48_000
        let them = heard.capture(.them, on: mac)
        them.begin(after: 0)
        mac.pass(2)
        mac.systemSound.rate = 16_000
        mac.tell(.them, .newRate)
        mac.pass(3)
        them.end()
        #expect(heard.blocks.gaps.count == 1)
        #expect(heard.blocks.wrong() < 0.01)
        #expect(heard.blocks.last.map { $0.end > 4.9 } == true)
    }

    @Test func aMissingMicrophoneIsToldOnceAndTakenBack() {
        mac.microphone.isMissing = true
        heard.capture(.me, on: mac).begin(after: 0)
        mac.pass(10)
        mac.microphone.isMissing = false
        mac.pass(6)
        #expect(heard.said == ["Your own voice is not recorded. It is not there.", "Your own voice is recorded now."])
        #expect(!heard.blocks.isEmpty)
    }

    @Test func nothingIsSaidAfterTheEnd() {
        mac.microphone.isMissing = true
        let me = heard.capture(.me, on: mac)
        me.begin(after: 0)
        mac.pass(4)   // three attempts fail, the fourth comes at 6 s
        mac.microphone.isMissing = false
        mac.microphone.opening = 3
        mac.later(3.5) { me.end() }
        mac.pass(10)
        #expect(heard.said == ["Your own voice is not recorded. It is not there."])
        #expect(mac.opened[.me]?.last == 6)
    }

    /// The devices put their sound in line for the work on it, so at the end some of it is still waiting.
    @Test func whatIsStillInLineAtTheEndIsKept() {
        var machine = mac.machine
        machine.now = { 1000.5 }
        machine.microphone = { io, hear, _, _ in
            for piece in 0..<100 {
                let start = Double(piece) / 100
                let samples = (0..<160).map { frame -> Float in Float(0.5 * tone(start + Double(frame) / 16_000)) }
                io.async { hear(Sound(samples: samples, rate: 16_000, time: 1000 + start)) }
            }
            return OpenedDevice(name: "pretend", close: {})
        }
        let heard = heard
        let me = ChannelCapture(.me, machine, origin: 1000, hear: { heard.blocks.append($0) }, say: { _ in })
        me.begin(after: 0)
        mac.pass(0)
        me.end()
        #expect(heard.blocks.gaps.isEmpty && heard.blocks.wrong() < 0.01)
        #expect(heard.blocks.last.map { $0.end > 0.999 } == true)
    }

    // MARK: silence

    @Test func silenceIsNoNewsOnceThePermissionIsProven() {
        mac.isProven = true
        mac.systemSound.isSilent = true
        heard.capture(.them, on: mac).begin(after: 0)
        mac.pass(45)
        #expect(heard.said.isEmpty)
        #expect(heard.blocks.last.map { $0.end > 44.9 } == true)
    }

    @Test func silenceWithoutProofIsToldWithoutAdviceThatEndsTheRecording() {
        mac.systemSound.isSilent = true
        heard.capture(.them, on: mac).begin(after: 0)
        mac.pass(19)
        #expect(heard.said.isEmpty)
        mac.pass(5)
        #expect(heard.said.count == 1)
        #expect(heard.said.first?.contains(Permission.systemSound.page) == true)
        #expect(heard.said.first?.contains("start the app again") == false)
        #expect(!mac.hasProof)
        mac.systemSound.isSilent = false
        mac.pass(2)
        #expect(heard.said.last == "The other side is heard now.")
        #expect(mac.hasProof)
    }

    // MARK: the built-in microphone in its raw state

    /// -73 dB, as measured on a MacBook while another program uses Apple's voice processing.
    @Test func aFarTooQuietBuiltInMicrophoneIsMadeLouder() {
        mac.microphone.loudness = 0.000_22 * 2.0.squareRoot()
        let me = heard.capture(.me, on: mac)
        me.begin(after: 0)
        mac.pass(1)
        let before = heard.blocks.last?.level ?? 1
        mac.microphone.isRawArray = true
        mac.pass(2)
        me.end()
        #expect(before < 0.0005)
        #expect(heard.blocks.last.map { $0.level > 0.01 } == true)
        #expect(heard.said.count == 1)
    }

    // MARK: both channels

    @Test func bothSidesStayInStepWhenTheMicrophoneChanges() async throws {
        let sound = CallSound(mac.machine)
        let stream = try await sound.start(channels: [.me, .them])
        mac.pass(2)
        mac.plugIn(.init(rate: 24_000, waking: 0.2))
        mac.pass(2)
        await sound.stop()
        let (me, them) = try await split(stream)
        #expect(mac.opened[.me]?.count == 2 && mac.opened[.them] == [0])
        #expect(them.gaps.isEmpty)
        #expect(me.gaps.count == 1 && me.gaps.allSatisfy { $0.to - $0.from < 0.35 })
        #expect(me.wrong() < 0.01 && them.wrong() < 0.01)
        #expect(me.last.map { $0.end > 3.9 } == true && them.last.map { $0.end > 3.9 } == true)
    }

    @Test func aMicrophoneThatHangsCostsTheOtherSideThreeSeconds() async throws {
        mac.microphone.opening = 7
        let sound = CallSound(mac.machine)
        let stream = try await sound.start(channels: [.me, .them])
        mac.pass(8)
        await sound.stop()
        let (me, them) = try await split(stream)
        #expect(mac.opened[.them] == [3])
        #expect(them.last.map { $0.end > 7.9 } == true && me.first.map { $0.start > 6.9 } == true)
    }

    @Test(.timeLimit(.minutes(1))) func theOtherSideDoesNotWaitForTheOwnersAnswer() async throws {
        mac.mustAsk = true
        var sound: CallSound? = CallSound(mac.machine)
        let notices = try #require(sound?.notices)
        let stream = try #require(try await sound?.start(channels: [.me, .them]))
        mac.pass(10)
        #expect(mac.opened[.them] == [0] && mac.opened[.me] == nil)
        await mac.sayYes()
        mac.pass(1)
        await sound?.stop()
        mac.pass(1)   // so that nothing holds on to the recording
        let (me, them) = try await split(stream)
        #expect(them.first.map { $0.start < 0.1 } == true && them.gaps.isEmpty)
        #expect(!me.isEmpty)
        sound = nil
        var said: [String] = []
        for await notice in notices { said.append(notice) }
        #expect(said.count == 2 && said.first?.hasPrefix("Your own voice is not recorded yet") == true)
        #expect(said.last == "Your own voice is recorded now.")
    }

    @Test(.timeLimit(.minutes(1))) func aNoIsToldWithoutAdviceThatEndsTheRecording() async throws {
        mac.mustAsk = true
        let sound = CallSound(mac.machine)
        let notices = sound.notices
        let stream = try await sound.start(channels: [.me, .them])
        await mac.answer(false)
        let told = await notices.first { _ in true }
        #expect(told?.hasPrefix("Your own voice is not recorded. After the call, allow it in System Settings") == true)
        mac.pass(1)
        #expect(mac.opened[.me] == nil && mac.opened[.them] == [0])
        await sound.stop()
        let (me, them) = try await split(stream)
        #expect(me.isEmpty && !them.isEmpty)
    }

    @Test func aYesAfterTheEndOpensNothing() async throws {
        mac.mustAsk = true
        let sound = CallSound(mac.machine)
        let stream = try await sound.start(channels: [.me, .them])
        mac.pass(1)
        await sound.stop()
        await mac.sayYes()
        mac.pass(1)
        #expect(mac.opened[.me] == nil)
        let (me, them) = try await split(stream)
        #expect(me.isEmpty && !them.isEmpty)
    }

    @Test func oneRecordingAtATime() async throws {
        let sound = CallSound(mac.machine)
        let first = try await sound.start(channels: [.me])
        await #expect(throws: FileProblem.self) { _ = try await sound.start(channels: [.them]) }
        await #expect(throws: FileProblem.self) { _ = try await sound.start(channels: [.mixed]) }
        mac.pass(1)
        await sound.stop()
        // The next one may begin at once, while the devices of the last one are still being closed.
        let second = try await sound.start(channels: [.them])
        mac.pass(1)
        await sound.stop()
        let me = try await split(first).me, them = try await split(second).them
        #expect(me.last.map { $0.end > 0.9 } == true)
        #expect(them.first.map { $0.start < 0.1 } == true && them.last.map { $0.end > 0.9 } == true)
    }

    /// A test has to hold on to its stream until here: letting go of it ends the recording.
    private func split(_ stream: AsyncThrowingStream<AudioBlock, Error>) async throws
        -> (me: [AudioBlock], them: [AudioBlock]) {
        var blocks: [AudioBlock] = []
        for try await block in stream { blocks.append(block) }
        return (blocks.filter { $0.channel == .me }, blocks.filter { $0.channel == .them })
    }
}
