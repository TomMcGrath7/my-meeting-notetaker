import Foundation
import Testing
@testable import MeetingKit

// The scripts are explained in DetectionTimeline.swift.

@Suite struct DetectionCallWatcherTests {
    typealias Calendar = CalendarRulesTests
    static let zoom = "https://zoom.us/j/87636383039", zoom2 = "https://zoom.us/j/99999999999"
    /// 14:00 to 14:30 on Zoom.
    let standup = CalendarRulesTests.event("Standup", link: zoom)
    /// 14:30 to 15:00 on Zoom.
    let review = CalendarRulesTests.event("Review", at: 30, link: zoom2)

    // MARK: the calendar asks

    @Test func aCallInTheCalendarIsAskedAboutAMinuteBeforeItsStart() {
        play([standup], """
        -10m calendar Standup
        -1m expect ask Standup
        4m expect withdraw       # nobody answered for five minutes
        40m wait                 # and it is not asked again
        """)
    }

    @Test func aMeetingWithGuestsIsAskedAboutWithoutALink() {
        play([Calendar.event("Talk", guests: 2), Calendar.event("Focus", at: 10, for: 60)], """
        -10m calendar Talk Focus
        -1m expect ask Talk
        0s not now
        60m wait
        """)
    }

    @Test func everyOccurrenceIsAskedAbout() {
        play([Calendar.event("Daily", for: 10, link: Self.zoom, id: "daily@1"), Calendar.event("Daily", at: 20, for: 10, link: Self.zoom, id: "daily@2")], """
        -10m calendar Daily
        -1m expect ask Daily
        0s not now
        19m expect ask Daily
        """)
    }

    @Test func anEventMovedToALaterTimeIsAskedAboutAgain() {
        play([standup], """
        -10m calendar Standup
        -1m expect ask Standup
        0s not now
        1m move Standup 20m
        19m expect ask Standup
        20m not now
        21m move Standup -5m     # to an earlier time: that was asked
        30m wait
        """)
    }

    @Test func aStartThatIsLongPastIsNotAskedAbout() {
        play([standup], "11m calendar Standup\n25m wait")
        play([standup], "9m calendar Standup\n9m expect ask Standup")
    }

    @Test func afterWakingOnlyAMeetingThatStillRunsIsAskedAbout() {
        play([standup], """
        -10m calendar Standup
        -5m sleep
        20m wake
        20m expect ask Standup
        """)
        play([standup], """
        -10m calendar Standup
        -5m sleep
        31m wake
        50m wait
        """)
        // It was asked about before the lid was closed.
        play([standup], """
        -10m calendar Standup
        -1m expect ask Standup
        0s not now
        1m sleep
        20m wake
        29m wait
        """)
    }

    // MARK: the microphone asks

    @Test func aCallAppIsAskedAboutAfterThreeSeconds() {
        play("""
        0s zoom on
        3s expect ask Zoom
        """)
        // Two seconds are no call, and half a second is no break.
        play("0s zoom on\n2s zoom off\n60s wait")
        play("0s zoom on\n1s zoom off\n1.4s zoom on\n3s expect ask Zoom")
        play("0s zoom on\n1s zoom off\n2s zoom on\n5s expect ask Zoom")
    }

    @Test func aBrowserOrAnUnknownAppIsAskedAboutAfterFifteenSeconds() {
        play("0s chrome on\n15s expect ask Google Chrome")
        play("0s chrome on\n14s chrome off\n60s wait")
        play("0s other on\n15s expect ask org.example.Other")
    }

    @Test func aMessengerNeedsSoundTooOrTwentySeconds() {
        play("0s whatsapp plays\n3s expect ask WhatsApp")
        play("0s whatsapp on\n10s whatsapp plays\n13s expect ask WhatsApp")
        play("0s whatsapp on\n20s expect ask WhatsApp")
        // A voice message.
        play("0s whatsapp on\n18s whatsapp off\n60s wait")
        // One that ends in the second in which we would have asked.
        play("0s wait\n0.6s whatsapp on\n20.7s whatsapp off\n60s wait")
    }

    @Test func dictationIsNeverAskedAbout() {
        play("0s siri on\n5m siri plays\n10m wait")
    }

    @Test func aCallThatAlreadyRunsAtTheStartIsOffered() {
        play([Calendar.event("Talk", at: -20, for: 60, guests: 2)], """
        0s calendar Talk
        0s zoom on
        3s expect ask Zoom / Talk
        """)
        // One that begins in the middle of a meeting without a link is another call.
        play([Calendar.event("Talk", at: -20, for: 60, guests: 2)], """
        0s calendar Talk
        0s siri on
        1s zoom on
        4s expect ask Zoom
        """)
    }

    // MARK: the same call is asked about once

    @Test func aYesToTheCalendarRecordsAtOnceAndTheCallJoinsIt() {
        play([standup], """
        -10m calendar Standup
        -1m expect ask Standup
        -30s yes
        -30s expect start Standup
        2m zoom on
        2m3s expect update Zoom / Standup
        20m zoom off
        20m5s expect stop callEnded 20m
        40m wait
        """)
    }

    @Test func aNoToTheCalendarHoldsWhenTheCallBegins() {
        play([standup], """
        -10m calendar Standup
        -1m expect ask Standup
        -30s not now
        0s zoom on
        10m zoom off
        11m zoom on              # still the same meeting
        29m wait
        """)
    }

    @Test(arguments: ["not now", "yes"]) func whatTheMicrophoneSawFirstTheCalendarDoesNotAsk(answer: String) {
        play([standup], """
        -10m calendar Standup
        -3m zoom on
        -2m57s expect ask Zoom / Standup
        -2m50s \(answer)
        \(answer == "yes" ? "-2m50s expect start Zoom / Standup" : "")
        20m wait
        """)
    }

    @Test func aCallThatBeginsWhileTheCalendarAsksIsTheSameQuestion() {
        play([standup], """
        -10m calendar Standup
        -1m expect ask Standup
        0s zoom on
        10s yes
        10s expect start Zoom / Standup
        10m zoom off
        10m5s expect stop callEnded 10m
        """)
        play([standup], """
        -10m calendar Standup
        -1m expect ask Standup
        0s zoom on
        4m expect withdraw       # seen during the call, and let pass
        20m wait
        """)
    }

    @Test func aQuestionNobodySawIsAskedOnceMoreWhenTheCallBegins() {
        play([standup], """
        -10m calendar Standup
        -1m expect ask Standup
        4m expect withdraw
        6m zoom on
        6m3s expect ask Zoom / Standup
        11m3s expect withdraw
        29m wait
        """)
    }

    @Test func whoLooksInEarlyIsAskedAgainWhenItIsTime() {
        play([standup], """
        -15m calendar Standup
        -10m zoom on
        -9m57s expect ask Zoom / Standup
        -9m zoom off
        -8m55s expect withdraw
        -1m expect ask Standup
        """)
    }

    @Test func notNowIsForThisCallOnly() {
        play("""
        0s zoom on
        3s expect ask Zoom
        5s not now
        1m zoom off
        1m4s zoom on             # only a new headset
        5m zoom off
        5m10s zoom on
        5m13s expect ask Zoom
        """)
    }

    @Test func notNowForAPageLastsWhileItIsMuted() {
        play("""
        0s chrome on
        15s expect ask Google Chrome
        20s not now
        1m chrome off
        2m chrome on
        5m chrome off
        8m chrome on
        8m15s expect ask Google Chrome
        """)
    }

    @Test func neverIsForTheApp() {
        let watcher = play("""
        0s zoom on
        3s expect ask Zoom
        5s never
        5s expect save us.zoom.xos never
        1m zoom off
        2m zoom on
        3m teams on
        3m3s expect ask Microsoft Teams
        """)
        #expect(watcher.settings.rules == ["us.zoom.xos": .never])
        // A page that is never recorded does not hide the call that begins next to it.
        play([standup], rules: ["com.google.Chrome": .never], """
        -10m calendar Standup
        -5m chrome on
        -1m expect ask Standup
        """)
        // The calendar does not ask about its meetings either.
        play([standup], rules: ["us.zoom.xos": .never], "-10m calendar Standup\n0s zoom on\n20m wait")
    }

    // MARK: never without a yes, never two questions

    @Test func anAppSetToAlwaysIsRecordedWithoutAQuestion() {
        play([standup], rules: ["US.zoom.XOS": .always], """
        -10m calendar Standup
        0s zoom on
        3s expect start Zoom / Standup
        10m zoom off
        10m5s expect stop callEnded 10m
        """)
        // It does not wait for the answer about another app.
        play(rules: ["us.zoom.xos": .always], """
        0s teams on
        3s expect ask Microsoft Teams
        5s zoom on
        8s expect withdraw
        8s expect start Zoom
        """)
    }

    @Test func aSecondCallWaitsForTheFirstQuestion() {
        play("""
        0s teams on
        1s zoom on
        3s expect ask Microsoft Teams
        10s not now
        10s expect ask Zoom
        """)
        play([standup], """
        -10m calendar Standup
        -61s whatsapp plays
        -1m expect ask Standup
        0s not now
        0s expect ask WhatsApp
        """)
    }

    @Test func nothingIsRecordedWithoutAnAnswer() {
        play("0s zoom on\n3s expect ask Zoom\n1m zoom off\n1m5s expect withdraw\n10m wait")
        play("0s zoom on\n3s expect ask Zoom\n5m3s expect withdraw\n20m wait")
    }

    // MARK: the end

    @Test func aCallAppThatLetsGoEndsTheRecordingAfterFiveSeconds() {
        let watcher = play("""
        0s zoom on
        3s expect ask Zoom
        5s yes
        5s expect start Zoom
        30m zoom off
        30m5s expect stop callEnded 30m
        """)
        #expect(watcher.state == .idle)
    }

    @Test func aChangeOfHeadsetEndsNothing() {
        play("""
        0s zoom on
        3s expect ask Zoom
        5s yes
        5s expect start Zoom
        1m zoom off
        1m4s zoom on
        1m5s zoom off
        1m9s zoom on
        10m wait
        """)
    }

    @Test func anotherCallAppMayTakeOver() {
        play("""
        0s zoom on
        3s expect ask Zoom
        5s yes
        5s expect start Zoom
        5m zoom off
        5m3s facetime on
        5m5s expect update FaceTime
        9m facetime off
        9m5s expect stop callEnded 9m
        """)
        // But not an app that only listens.
        play("""
        0s zoom on
        3s expect ask Zoom
        5s yes
        5s expect start Zoom
        5m zoom off
        5m1s siri on
        5m1s other on
        5m5s expect stop callEnded 5m
        5m16s expect ask org.example.Other
        """)
    }

    @Test func aPageThatLetsGoGetsAQuestionWithACountdown() {
        play("""
        0s chrome on
        15s expect ask Google Chrome
        20s yes
        20s expect start Google Chrome
        5m chrome off
        5m5s expect ask to stop: microphoneFree 30s
        5m35s expect withdraw stop
        5m35s expect stop callEnded 5m
        """)
    }

    @Test func aMutedPageGoesOn() {
        play("""
        0s chrome on
        15s expect ask Google Chrome
        20s yes
        20s expect start Google Chrome
        5m chrome off
        5m5s expect ask to stop: microphoneFree 30s
        5m20s chrome on
        5m20s expect withdraw stop
        6m chrome off
        6m5s expect ask to stop: microphoneFree 30s
        6m10s go on
        20m chrome on
        21m chrome off
        21m5s expect ask to stop: microphoneFree 30s
        21m9s it is over
        21m9s expect stop owner 21m
        30m wait
        """)
    }

    @Test func silenceIsOnlyAReasonToAsk() {
        play("""
        0s zoom on
        3s expect ask Zoom
        5s yes
        5s expect start Zoom
        15m quiet 20m 9m         # one side has spoken
        20m quiet 11m 10m
        20m expect ask to stop: silence
        50m quiet 1m 0s
        50m expect withdraw stop
        70m quiet 10m 10m
        70m expect ask to stop: silence
        71m go on
        80m quiet 20m 20m
        90m quiet 0s 0s
        110m quiet 11m 11m
        110m expect ask to stop: silence
        111m it is over
        111m expect stop owner 111m
        """)
    }

    @Test func theEndInTheCalendarIsOnlyAReasonToAsk() {
        play([standup], """
        -10m calendar Standup
        -2m zoom on
        -1m57s expect ask Zoom / Standup
        0s yes
        0s expect start Zoom / Standup
        29m quiet 3m 2m
        30m quiet 5s 0s
        40m quiet 1m 1m
        40m expect ask to stop: eventOver
        41m go on
        90m quiet 2m 2m
        91m zoom off
        91m5s expect stop callEnded 91m
        """)
    }

    @Test func teamsKeepsTheMicrophoneAfterTheCall() {
        play("""
        0s teams on
        3s expect ask Microsoft Teams
        5s yes
        5s expect start Microsoft Teams
        10m teams ended
        10m expect stop callEnded 10m
        15m teams off            # only now
        20m teams on
        20m3s expect ask Microsoft Teams
        """)
        // While the question is open.
        play("0s teams on\n3s expect ask Microsoft Teams\n9s teams ended\n9s expect withdraw\n60s wait")
    }

    @Test func whatIsStartedByHandEndsByHandOrByTheQuestion() {
        play("""
        0s press record
        0s expect start
        90m press stop
        90m expect stop owner 90m
        """)
        play("""
        0s zoom on
        1s press record
        1s expect start Zoom
        10m zoom off
        10m5s expect ask to stop: microphoneFree 30s
        10m10s go on
        60m press stop
        60m expect stop owner 60m
        """)
        play("""
        0s zoom on
        3s expect ask Zoom
        4s press record          # as good as a yes
        4s expect withdraw
        4s expect start Zoom
        5s press record          # it runs
        10m press stop
        10m expect stop owner 10m
        30m wait                 # the call goes on, and no is no
        """)
    }

    @Test func aMeetingInARoomGetsItsNameFromTheCalendar() {
        play([Calendar.event("Talk", guests: 2)], "1m calendar Talk\n1m expect ask Talk\n2m not now\n3m press record\n3m expect start Talk")
    }

    @Test func aPageDoesNotEndTheRecordingOfARoom() {
        play([Calendar.event("Talk", for: 60, guests: 2)], """
        -10m calendar Talk
        -1m expect ask Talk
        0s yes
        0s expect start Talk
        10m chrome on            # somebody looks something up by voice
        10m15s expect update Google Chrome / Talk
        10m20s chrome off
        10m25s expect ask to stop: microphoneFree
        50m wait                 # nobody looks at the screen
        """)
        // The same with a link: here the page was the call.
        play([standup], """
        -10m calendar Standup
        -1m expect ask Standup
        0s yes
        0s expect start Standup
        1m chrome on
        1m15s expect update Zoom / Standup
        10m chrome off
        10m5s expect ask to stop: microphoneFree 30s
        10m35s expect withdraw stop
        10m35s expect stop callEnded 10m
        """)
    }

    @Test func whoFallsOutOfACallAndComesBackIsAskedAgain() {
        play([standup], """
        0s calendar Standup
        0s expect ask Standup
        1s zoom on
        5s yes
        5s expect start Zoom / Standup
        10m zoom off
        10m5s expect stop callEnded 10m
        11m zoom on
        11m3s expect ask Zoom / Standup
        """)
    }

    // MARK: back to back

    @Test func twoCallsInARowAreTwoMeetings() {
        play([standup, review], """
        -10m calendar Standup Review
        -1m expect ask Standup
        0s yes
        0s expect start Standup
        1m zoom on
        1m3s expect update Zoom / Standup
        29m zoom off
        29m5s expect stop callEnded 29m
        29m5s expect ask Review
        29m20s zoom on
        29m30s yes
        29m30s expect start Zoom / Review
        58m zoom off
        58m5s expect stop callEnded 58m
        """)
    }

    @Test func theNextCallInAnotherAppIsAnotherMeeting() {
        let teams = Calendar.event("Budget", at: 30, link: "https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc%40thread.v2/0")
        play([standup, teams], """
        1m calendar Standup Budget
        1m expect ask Standup
        1m zoom on
        2m yes
        2m expect start Zoom / Standup
        30m teams on             # joined before the old one was left
        30m10s zoom off
        30m15s expect stop nextCall 30m10s
        30m15s expect ask Microsoft Teams / Budget
        30m20s yes
        30m20s expect start Microsoft Teams / Budget
        """)
    }

    /// The page may be in the next call or only loaded anew, so the first recording goes on until the owner says so.
    @Test func theNextCallInTheSameBrowserIsAnotherMeetingWhenTheOwnerSaysSo() {
        let a = Calendar.event("First", link: "https://meet.google.com/abc-defg-hij"), b = Calendar.event("Second", at: 30, link: "https://meet.google.com/xyz-defg-hij")
        play([a, b], """
        1m calendar First Second
        1m expect ask First
        1m chrome on
        1m20s yes
        1m20s expect start Google Meet / First
        29m30s chrome off
        29m35s expect ask to stop: microphoneFree 30s
        29m50s chrome on
        29m50s expect withdraw stop
        29m50s expect ask to stop: nextCall
        30m it is over
        30m expect stop nextCall 30m
        30m expect ask Google Meet / Second
        """)
    }

    // MARK: sleep

    @Test func aRecordingEndsWhenTheMacGoesToSleep() {
        play("""
        0s zoom on
        3s expect ask Zoom
        5s yes
        5s expect start Zoom
        10m sleep
        10m expect stop sleep 10m
        60m wake
        60m3s expect ask Zoom    # still there
        """)
        // Nobody said that it would go to sleep.
        play("""
        0s zoom on
        3s expect ask Zoom
        5s yes
        5s expect start Zoom
        10m doze
        60m wake
        60m expect stop sleep 10m
        60m zoom off
        70m wait
        """)
        // It is said twice that the Mac is awake.
        play("0s sleep\n5m wake\n5m1s press record\n5m1s expect start\n5m2s wake\n10m wait")
    }

    @Test func aQuestionDoesNotOutliveSleep() {
        play([standup], """
        -10m calendar Standup
        -1m expect ask Standup
        0s sleep
        0s expect withdraw
        1m yes
        15m wake
        15m expect ask Standup
        """)
    }

    // MARK: a no, a page and an old moment reach no further than they should

    @Test func aRecordingToTryItOutDoesNotSilenceTheMeeting() {
        play([standup], """
        -15m calendar Standup
        -12m press record
        -12m expect start        # not under the name of the meeting
        -11m press stop
        -11m expect stop owner -11m
        -1m expect ask Standup
        0s zoom on
        1m yes
        1m expect start Zoom / Standup
        29m zoom off
        29m5s expect stop callEnded 29m
        """)
        // It broke off before the calendar would have asked.
        play([standup], """
        -15m calendar Standup
        -90s press record
        -90s expect start Standup
        -70s recording broke off
        -1m expect ask Standup
        """)
        // Stopped when the calendar would have asked already: then the microphone does.
        play([standup], """
        -15m calendar Standup
        -80s press record
        -80s expect start Standup
        -30s press stop
        -30s expect stop owner -30s
        0s zoom on
        3s expect ask Zoom / Standup
        """)
    }

    @Test func whoJoinsEarlyAndIsNotAtTheDeskIsAskedAgainWhenItIsTime() {
        play([standup], """
        -15m calendar Standup
        -10m zoom on
        -9m57s expect ask Zoom / Standup
        -4m57s expect withdraw
        -1m expect ask Zoom / Standup
        """)
        // Recorded and left again long before the start.
        play([standup], """
        -15m calendar Standup
        -10m zoom on
        -9m57s expect ask Zoom / Standup
        -9m57s yes
        -9m57s expect start Zoom / Standup
        -8m zoom off
        -7m55s expect stop callEnded -8m
        -1m expect ask Standup
        """)
    }

    @Test func afterGoOnTheEndIsNotTheMomentThePageWasMuted() {
        play("""
        0s chrome on
        15s expect ask Google Chrome
        15s yes
        15s expect start Google Chrome
        5m chrome off
        5m5s expect ask to stop: microphoneFree 30s
        5m10s go on
        60m quiet 10m 10m
        60m expect ask to stop: silence
        61m it is over
        61m expect stop owner 61m
        """)
        // In a room the page is not what the recording is about, however late the answer comes.
        play([Calendar.event("Talk", for: 60, guests: 2)], """
        -2m calendar Talk
        -1m expect ask Talk
        -1m yes
        -1m expect start Talk
        10m chrome on
        10m15s expect update Google Chrome / Talk
        10m20s chrome off
        10m25s expect ask to stop: microphoneFree
        50m it is over
        50m expect stop owner 50m
        """)
        // "Go on" is not overruled when the meeting is five minutes old.
        play([standup], """
        -2m calendar Standup
        -1m expect ask Standup
        -1m yes
        -1m expect start Standup
        1m zoom on
        1m3s expect update Zoom / Standup
        3m zoom off
        3m5s expect ask to stop: microphoneFree 30s
        3m10s go on
        9m wait
        """)
    }

    @Test func aPageLoadedAnewDoesNotEndAMeetingThatRunsOver() {
        let first = Calendar.event("First", link: "https://meet.google.com/abc-defg-hij"), second = Calendar.event("Second", at: 30, link: "https://meet.google.com/xyz-defg-hij")
        play([first, second], """
        1m calendar First Second
        1m expect ask First
        1m chrome on
        1m20s yes
        1m20s expect start Google Meet / First
        33m chrome off
        33m5s expect ask to stop: microphoneFree 30s
        33m7s chrome on
        33m7s expect withdraw stop
        33m7s expect ask to stop: nextCall
        44m go on                # nobody looked for a while, and nothing was lost
        45m quiet 5s 0s
        46m chrome off
        46m5s expect ask to stop: microphoneFree 30s
        46m35s expect withdraw stop
        46m35s expect stop callEnded 46m
        """)
    }

    @Test func aCallInAnAppTheEventDoesNotNameEndsItsRecording() {
        play([Calendar.event("Anna", guests: 1)], """
        -2m calendar Anna
        -1m expect ask Anna
        -1m yes
        -1m expect start Anna
        0s whatsapp plays
        3s expect update WhatsApp / Anna
        20m whatsapp off
        20m5s expect ask to stop: microphoneFree 30s
        20m35s expect withdraw stop
        20m35s expect stop callEnded 20m
        """)
        // The calendar added a link to Meet by itself, and everybody met on Zoom.
        play([Calendar.event("Sync", guests: 1, link: "https://meet.google.com/abc-defg-hij")], """
        -2m calendar Sync
        -1m expect ask Sync
        -1m yes
        -1m expect start Sync
        0s zoom on
        3s expect update Zoom / Sync
        20m zoom off
        20m5s expect ask to stop: microphoneFree 30s
        20m35s expect withdraw stop
        20m35s expect stop callEnded 20m
        """)
    }

    @Test func notNowToALongEventDoesNotSilenceLaterCalls() {
        play([Calendar.event("Office", for: 480, link: Self.zoom)], """
        -2m calendar Office
        -1m expect ask Office
        0s not now
        1m zoom on               # this is the call he said no to
        30m zoom off
        32m zoom on              # and still is
        40m zoom off
        120m zoom on
        120m3s expect ask Zoom / Office
        """)
    }

    @Test func aPageDoesNotTakeOverTheRecordingOfACallApp() {
        play("""
        0s zoom on
        3s expect ask Zoom
        3s yes
        3s expect start Zoom
        30m chrome on            # it listens to a question, say
        30m2s zoom off
        30m7s expect stop callEnded 30m2s
        30m15s expect ask Google Chrome
        """)
    }

    @Test func pressingRecordIsNotAboutAPageThatListens() {
        // The owner said that this browser is never recorded.
        play(rules: ["com.google.Chrome": .never], """
        0s chrome on
        1m press record
        1m expect start
        10m chrome off
        60m wait
        """)
        // It has only just opened the microphone: it may be the call, so there is a question, but no countdown.
        play("""
        0s chrome on
        1s press record
        1s expect start
        15s expect update Google Chrome
        10m chrome off
        10m5s expect ask to stop: microphoneFree
        60m wait
        """)
    }

    @Test func aTickBeforeTheWordThatTheMacIsAwakeHidesNoSleep() {
        play("""
        0s zoom on
        3s expect ask Zoom
        3s yes
        3s expect start Zoom
        10m doze
        60m stir
        60m0.5s wake
        60m0.5s expect stop sleep 10m
        60m4s expect ask Zoom
        """)
    }

    // MARK: no meeting is lost without a word

    static let teams = "https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc%40thread.v2/0"
    /// 14:00 to 14:30 and 14:30 to 15:00, in the same browser.
    let first = CalendarRulesTests.event("First", link: "https://meet.google.com/abc-defg-hij")
    let second = CalendarRulesTests.event("Second", at: 30, link: "https://meet.google.com/xyz-defg-hij")
    /// 14:30 to 15:00 on Teams.
    let budget = CalendarRulesTests.event("Budget", at: 30, link: teams)

    @Test(arguments: [CallWatcher.Rule.ask, .always]) func theEndOfOneCallIsNoNoToTheNextInAnotherApp(rule: CallWatcher.Rule) {
        play([first, Calendar.event("Second", at: 30, link: Self.zoom)], rules: ["us.zoom.xos": rule], """
        1m calendar First Second
        1m expect ask First
        1m chrome on
        1m20s yes
        1m20s expect start Google Meet / First
        29m50s zoom on
        29m55s chrome off
        30m expect ask to stop: microphoneFree 30s
        30m2s it is over
        30m2s expect stop owner 29m55s
        30m2s expect \(rule == .ask ? "ask" : "start") Zoom / Second
        """)
    }

    @Test func pressingStopIsNoNoToTheNextCallInAnotherApp() {
        play([standup, budget], """
        1m calendar Standup Budget
        1m expect ask Standup
        1m zoom on
        2m yes
        2m expect start Zoom / Standup
        29m55s teams on
        30m press stop
        30m expect stop owner 30m
        30m expect ask Microsoft Teams / Budget
        """)
    }

    @Test func theNextCallMayBeJoinedEarly() {
        play([standup, budget], """
        1m calendar Standup Budget
        1m expect ask Standup
        1m zoom on
        2m yes
        2m expect start Zoom / Standup
        27m teams on
        27m5s zoom off
        27m10s expect stop nextCall 27m5s
        27m10s expect ask Microsoft Teams / Budget
        """)
        // Also after a call the calendar knows nothing of.
        play([budget], """
        1m calendar Budget
        1m zoom on
        1m3s expect ask Zoom
        1m5s yes
        1m5s expect start Zoom
        27m teams on
        27m5s zoom off
        27m10s expect stop nextCall 27m5s
        27m10s expect ask Microsoft Teams / Budget
        """)
    }

    @Test func theNextCallAfterAMeetingInARoomIsAskedAbout() {
        play([Calendar.event("Talk", guests: 2), budget], """
        -10m calendar Talk Budget
        -1m expect ask Talk
        0s yes
        0s expect start Talk
        27m teams on
        27m3s expect ask to stop: nextCall
        27m10s it is over
        27m10s expect stop nextCall 27m10s
        27m10s expect ask Microsoft Teams / Budget
        """)
        // Only when he says that it is still the same meeting does the app belong to it.
        play([Calendar.event("Talk", guests: 2), budget], """
        -10m calendar Talk Budget
        -1m expect ask Talk
        0s yes
        0s expect start Talk
        27m teams on
        27m3s expect ask to stop: nextCall
        27m10s go on
        27m10s expect update Microsoft Teams / Talk
        29m wait
        """)
    }

    @Test func theNextCallJoinsWhateverTheLinkOfTheMeetingInTheRoom() {
        // They sit in one room, and nobody opens Zoom.
        play([standup, budget], """
        -10m calendar Standup Budget
        -1m expect ask Standup
        0s yes
        0s expect start Standup
        27m teams on
        27m3s expect ask to stop: nextCall
        27m10s it is over
        27m10s expect stop nextCall 27m10s
        27m10s expect ask Microsoft Teams / Budget
        """)
        play([Calendar.event("Talk", guests: 2), Calendar.event("Family", at: 30, link: "https://call.whatsapp.com/video/abcdef")], """
        -10m calendar Talk Family
        -1m expect ask Talk
        0s yes
        0s expect start Talk
        27m whatsapp plays
        27m3s expect ask to stop: nextCall
        55m whatsapp off
        55m5s expect withdraw stop
        55m5s expect ask to stop: microphoneFree
        """)
    }

    @Test func aMeetingThatGoesOnWithoutItsPageDoesNotTakeInTheNextOne() {
        play([Calendar.event("Talk", guests: 2), budget], """
        -10m calendar Talk Budget
        -1m expect ask Talk
        0s yes
        0s expect start Talk
        5m chrome on
        5m15s expect update Google Chrome / Talk
        10m chrome off
        10m5s expect ask to stop: microphoneFree
        10m10s go on
        27m teams on
        27m3s expect ask to stop: nextCall
        27m10s it is over
        27m10s expect stop nextCall 27m10s
        27m10s expect ask Microsoft Teams / Budget
        """)
    }

    @Test func aPageThatJoinsTheNextMeetingAfterAGoOnIsAskedAbout() {
        let meet = Calendar.event("Meet", at: 30, link: "https://meet.google.com/abc-defg-hij")
        play([Calendar.event("Talk", guests: 2), meet], """
        -10m calendar Talk Meet
        -1m expect ask Talk
        0s yes
        0s expect start Talk
        5m zoom on
        5m3s expect update Zoom / Talk
        10m zoom off
        10m5s expect ask to stop: microphoneFree 30s
        10m10s go on
        27m chrome on
        27m15s expect ask to stop: nextCall
        27m20s it is over
        27m20s expect stop nextCall 27m20s
        27m20s expect ask Google Meet / Meet
        """)
        // Also after a call the calendar knows nothing of.
        play([meet], """
        1m calendar Meet
        1m zoom on
        1m3s expect ask Zoom
        2m press record
        2m expect withdraw
        2m expect start Zoom
        10m zoom off
        10m5s expect ask to stop: microphoneFree 30s
        10m10s go on
        27m chrome on
        27m15s expect ask to stop: nextCall
        """)
    }

    @Test func aMomentOnTheMicrophoneNeverEndsAMeetingThatGoesOn() {
        play([first], """
        -10m calendar First
        -1m expect ask First
        0s chrome on
        15s yes
        15s expect start Google Meet / First
        10m chrome off
        10m5s expect ask to stop: microphoneFree 30s
        10m10s go on
        15m zoom on              # the preview of the camera
        15m0.5s zoom off
        20m zoom on
        20m3s expect update Zoom / First
        21m zoom off
        21m5s expect ask to stop: microphoneFree
        60m wait
        """)
        // Nor does it take the question away before the owner has answered.
        play([first], """
        -10m calendar First
        -1m expect ask First
        0s chrome on
        15s yes
        15s expect start Google Meet / First
        10m chrome off
        10m5s expect ask to stop: microphoneFree 30s
        10m10s zoom on
        10m10.5s zoom off
        10m20s go on
        15m wait
        """)
    }

    @Test func aRecordedMeetingIsNotRefusedAnyMore() {
        let sync = Calendar.event("Sync", link: Self.teams)
        // The early no was to the call in the browser. Then the owner records it after all, and closes the lid.
        play([sync], """
        -10m calendar Sync
        -3m chrome on
        -2m45s expect ask Microsoft Teams / Sync
        -2m40s not now
        -2m press record
        -2m expect start Microsoft Teams / Sync
        0s sleep
        0s expect stop sleep 0s
        1m wake
        1m expect ask Sync
        """)
        play([sync], """
        -10m calendar Sync
        -3m chrome on
        -2m45s expect ask Microsoft Teams / Sync
        -2m40s not now
        -2m35s chrome off
        -1m expect ask Sync
        -50s yes
        -50s expect start Sync
        -30s chrome on
        -15s expect update Microsoft Teams / Sync
        1m sleep
        1m expect stop sleep 1m
        2m wake
        2m expect ask Sync
        """)
    }

    /// First is recorded in the browser, which was away for a moment just before Second begins.
    let isItTheNext = """
    1m calendar First Second
    1m expect ask First
    1m yes
    1m expect start First
    1m1s chrome on
    1m16s expect update Google Meet / First
    29m30s chrome off
    29m35s expect ask to stop: microphoneFree 30s
    29m50s chrome on
    29m50s expect withdraw stop
    29m50s expect ask to stop: nextCall

    """

    @Test(arguments: [CallWatcher.Rule.ask, .always]) func theQuestionAboutTheNextCallGoesWithTheEvent(rule: CallWatcher.Rule) {
        // Second is cancelled. Then a press on stop is about the only call there is.
        play([first, second], rules: ["com.google.Chrome": rule], isItTheNext + """
        30m10s calendar First
        30m10s expect withdraw stop
        35m press stop
        35m expect stop owner 35m
        50m wait
        """)
        // Or Second is over, and nobody has answered. The other questions are free again.
        play([first, second], rules: ["com.google.Chrome": rule], isItTheNext + """
        60m expect withdraw stop
        61m quiet 10m 10m
        61m expect ask to stop: silence
        65m press stop
        65m expect withdraw stop
        65m expect stop owner 65m
        80m wait
        """)
    }

    @Test func theQuestionAboutTheNextCallIsAboutThatOneEvent() {
        // Budget is cancelled, and Teams stays. Another meeting on Teams does not bring the question back.
        play([Calendar.event("Talk", guests: 2), budget, Calendar.event("Later", at: 35, for: 25, link: Self.teams)], """
        -10m calendar Talk Budget
        -1m expect ask Talk
        0s yes
        0s expect start Talk
        27m teams on
        27m3s expect ask to stop: nextCall
        28m calendar Talk
        28m expect update Microsoft Teams / Talk
        28m expect withdraw stop
        35m calendar Talk Later
        36m wait
        """)
        // Nor does one that is there already keep it.
        play([first, second, Calendar.event("Third", at: 40, link: "https://meet.google.com/abc-defg-hij")], isItTheNext + """
        30m10s calendar First Third
        30m10s expect withdraw stop
        36m wait
        """)
    }

    @Test func theQuestionAboutTheNextCallWaitsForTheApp() {
        play([first, second], isItTheNext + """
        31m chrome off
        31m5s expect withdraw stop
        31m5s expect ask to stop: microphoneFree 30s
        31m10s go on
        34m chrome on
        34m15s expect ask to stop: nextCall
        """)
        // Moved by a few minutes, Second is still what the browser is in.
        play([first, second], isItTheNext + """
        31m move Second 3m
        32m it is over
        32m expect stop nextCall 32m
        32m expect ask Google Meet / Second
        """)
        // Moved further away it is another event, and gets a question of its own.
        play([first, second], isItTheNext + """
        31m move Second 20m
        31m expect withdraw stop
        48m chrome off
        48m expect ask to stop: eventOver
        48m5s expect withdraw stop
        48m5s expect ask to stop: microphoneFree 30s
        48m10s chrome on
        48m10s expect withdraw stop
        48m10s expect ask to stop: nextCall
        """)
    }

    @Test func pressingStopNeverStartsARecording() {
        play([first, second], rules: ["com.google.Chrome": .always], isItTheNext + """
        31m press stop
        31m expect withdraw stop
        31m expect stop owner 31m
        31m expect ask Google Meet / Second
        """)
        play([standup, budget], rules: ["com.microsoft.teams2": .always], """
        1m calendar Standup Budget
        1m expect ask Standup
        1m zoom on
        2m yes
        2m expect start Zoom / Standup
        29m59s teams on
        30m press stop
        30m expect stop owner 30m
        30m2s expect ask Microsoft Teams / Budget
        30m10s not now
        40m teams off
        50m teams on             # another call, and that one is always recorded
        50m3s expect start Microsoft Teams / Budget
        """)
    }

    @Test func theNextCallIsAskedAboutWhenTheRecordingBreaksOff() {
        play([Calendar.event("Talk", guests: 2), budget], """
        -10m calendar Talk Budget
        -1m expect ask Talk
        0s yes
        0s expect start Talk
        27m teams on
        27m3s expect ask to stop: nextCall
        27m10s recording broke off
        27m10s expect withdraw stop
        27m10s expect ask Microsoft Teams / Budget
        """)
    }

    @Test func aNoBeforeTheMacSleptIsNotOneToTheMeetingAfterIt() {
        play([standup], """
        -15m calendar Standup
        -10m zoom on
        -9m57s expect ask Zoom / Standup
        -9m50s not now
        -9m sleep
        5m wake
        5m expect ask Standup
        5m0.2s zoom off          # the Mac says only now that Zoom is gone
        """)
        // Slept for so short a time that the no still holds, if Zoom is still there.
        let begin = """
        -15m calendar Standup
        -5m zoom on
        -4m57s expect ask Zoom / Standup
        -90s not now
        -80s sleep
        1m wake

        """
        play([standup], begin + """
        1m0.2s zoom off
        1m0.2s expect ask Standup
        """)
        play([standup], begin + """
        9m wait
        """)
    }

    @Test func aNoToTheCallInOneAppIsNotForgottenForAnother() {
        play([Calendar.event("Sync", link: Self.teams)], """
        -15m calendar Sync
        -3m chrome on
        -2m45s expect ask Microsoft Teams / Sync
        -2m40s not now
        -2m teams on
        -1m57s expect ask Microsoft Teams / Sync
        -1m55s not now
        -1m50s teams off
        -1m50s chrome off
        -1m40s chrome on
        5m wait
        """)
    }

    @Test func aPageThatTriesTheMicrophoneDoesNotTakeTheQuestionWithIt() {
        let talk = Calendar.event("Talk", guests: 2)
        play([talk], """
        -10m calendar Talk
        -61s chrome on
        -1m expect ask Talk
        -59.5s chrome off
        4m expect withdraw
        """)
        // It held the microphone long enough to be asked about: then the meeting is still ahead when it lets go.
        play([talk], """
        -10m calendar Talk
        -80s chrome on
        -65s expect ask Google Chrome / Talk
        -50s chrome off
        3m55s expect withdraw
        """)
        // The app only seemed to be in the call still when the Mac woke up.
        play([standup], """
        0s calendar Standup
        0s expect ask Standup
        0s zoom on
        3s yes
        3s expect start Zoom / Standup
        10m sleep
        10m expect stop sleep 10m
        20m wake
        20m expect ask Standup
        20m0.2s zoom off
        25m expect withdraw
        """)
    }

    @Test func aNoLongBeforeTheMeetingIsNotOneToTheMeeting() {
        let sync = Calendar.event("Sync", link: Self.teams)
        play([sync], """
        -15m calendar Sync
        -10m chrome on
        -9m45s expect ask Microsoft Teams / Sync
        -9m40s not now
        -2m30s chrome off
        -1m expect ask Sync
        """)
        // The page still listens when the meeting begins in the app.
        play([sync], """
        -15m calendar Sync
        -10m chrome on
        -9m45s expect ask Microsoft Teams / Sync
        -9m40s not now
        0s teams on
        3s expect ask Microsoft Teams / Sync
        """)
        // A recording stopped long before the start, while the call goes on.
        play([standup], """
        -15m calendar Standup
        -10m zoom on
        -9m57s expect ask Zoom / Standup
        -9m50s yes
        -9m50s expect start Zoom / Standup
        -8m press stop
        -8m expect stop owner -8m
        -1m expect ask Standup
        """)
    }

    @Test func aNoJustBeforeTheMeetingHoldsWhenThePageIsMuted() {
        play([first], """
        -10m calendar First
        -2m chrome on
        -1m45s expect ask Google Meet / First
        -1m40s not now
        -1m30s chrome off
        -1m20s chrome on
        5m wait
        """)
        play([standup], """
        -10m calendar Standup
        -3m zoom on
        -2m57s expect ask Zoom / Standup
        -2m50s not now
        -2m40s zoom off
        -2m30s zoom on
        5m wait
        """)
    }

    @Test func theQuestionAboutTheNextCallComesBeforeTheOneAboutSilence() {
        play([first, second], """
        1m calendar First Second
        1m expect ask First
        1m chrome on
        1m20s yes
        1m20s expect start Google Meet / First
        18m chrome off
        18m5s expect ask to stop: microphoneFree 30s
        18m10s go on
        28m quiet 10m 10m
        28m expect ask to stop: silence
        29m40s chrome on
        29m55s expect withdraw stop
        29m55s expect ask to stop: nextCall
        30m it is over
        30m expect stop nextCall 30m
        30m expect ask Google Meet / Second
        """)
    }

    @Test func pressingStopIsNoAnswerToTheQuestionAboutTheNextCall() {
        let begin = """
        1m calendar First Second
        1m expect ask First
        1m chrome on
        1m20s yes
        1m20s expect start Google Meet / First
        33m chrome off
        33m5s expect ask to stop: microphoneFree 30s
        33m10s chrome on
        33m10s expect withdraw stop
        33m10s expect ask to stop: nextCall

        """
        play([first, second], begin + """
        44m press stop
        44m expect withdraw stop
        44m expect stop owner 44m
        44m expect ask Google Meet / Second
        """)
        // He said that it is the same call, and then ended it. The calendar has not asked about the other one yet.
        play([first, second], begin + """
        34m go on
        36m press stop
        36m expect stop owner 36m
        36m expect ask Second
        """)
    }

    @Test func aWordThatComesLateDoesNotMoveTheClock() {
        play("""
        0s zoom on
        3s expect ask Zoom
        5s yes
        5s expect start Zoom
        5m zoom off
        5m1s clock -5s
        5m1.2s quiet 0s 0s       # said five seconds ago
        5m1.2s clock 5s
        5m2s zoom on             # away for two seconds, not for seven
        10m wait
        """)
    }

    @Test func aQuestionDoesNotRunOutWhileTheMacSleeps() {
        play([standup], """
        -10m calendar Standup
        -1m expect ask Standup
        0s zoom on
        10s doze
        15m stir                 # nobody has said yet that it slept
        15m0.5s wake
        15m0.5s expect withdraw
        15m0.5s expect ask Standup
        """)
    }

    @Test func aQuestionPushedAsideByARecordingComesBack() {
        play(rules: ["us.zoom.xos": .always], """
        0s other on
        15s expect ask org.example.Other
        16s zoom on
        19s expect withdraw
        19s expect start Zoom
        5m zoom off
        5m5s expect stop callEnded 5m
        5m5s expect ask org.example.Other
        """)
    }

    @Test func anAppThatTriesTheMicrophoneDoesNotMoveTheEnd() {
        play("""
        0s zoom on
        3s expect ask Zoom
        5s yes
        5s expect start Zoom
        5m zoom off
        5m3s facetime on
        5m4s facetime off
        5m5s expect stop callEnded 5m
        """)
    }

    // MARK: awkward cases

    @Test func twoCallsAtOnceAreOneRecording() {
        play("""
        0s zoom on
        3s expect ask Zoom
        5s yes
        5s expect start Zoom
        1m teams on
        2m teams off
        3m facetime on
        5m zoom off
        5m5s expect update FaceTime
        6m facetime off
        6m5s expect stop callEnded 6m
        """)
        // Teams was there before the recording: it is not what the recording is about.
        play("""
        0s zoom on
        1s teams on
        3s expect ask Zoom
        5s yes
        5s expect start Zoom
        5m zoom off
        5m5s expect stop callEnded 5m
        5m5s expect ask Microsoft Teams
        """)
    }

    @Test func anAnswerThatComesTooLateCountsForNothing() {
        play("""
        0s zoom on
        3s expect ask Zoom
        10s zoom off
        15s expect withdraw      # not before: it could be a new headset
        16s yes
        20s zoom on
        23s expect ask Zoom
        24s yes to the first
        25s yes
        25s expect start Zoom
        26s not now
        30s yes
        40s it is over
        1m wait
        """)
    }

    @Test func wordOfAnOldRecordingIsNotTakenForTheNewOne() {
        play("""
        0s press record
        0s expect start
        10s press stop
        10s expect stop owner 10s
        11s press record
        11s expect start
        12s recording one broke off
        20s press stop
        20s expect stop owner 20s
        """)
    }

    @Test func aRecordingThatFailsIsNotAskedAboutAgain() {
        for end in ["failed", "broke off"] {
            let watcher = play("""
            0s zoom on
            3s expect ask Zoom
            5s yes
            5s expect start Zoom
            6s recording \(end)
            5m zoom off
            6m zoom on
            6m3s expect ask Zoom
            """)
            #expect(watcher.state != .idle)
        }
    }

    @Test func aClockThatGoesBackStopsNothingAndAsksNothingTwice() {
        play([standup], """
        -10m calendar Standup
        -1m expect ask Standup
        0s yes
        0s expect start Standup
        1m zoom on
        1m3s expect update Zoom / Standup
        10m clock -10m
        11m zoom off
        11m4s zoom on
        20m zoom off
        20m5s expect stop callEnded 20m
        40m wait
        """)
        // Each time we lose no more than the second since the last tick.
        play("0s zoom on\n1s clock -1h\n4s expect ask Zoom\n1m clock -1h\n5m5s expect withdraw")
        play("0s zoom on\n3s expect ask Zoom\n5s yes\n5s expect start Zoom\n1m clock 1h\n10m zoom off\n10m5s expect stop callEnded 10m")
    }

    @Test func anEventMovedOrDeletedWhileTheQuestionIsOpenTakesItAway() {
        play([standup], """
        -10m calendar Standup
        -1m expect ask Standup
        -30s move Standup 15m
        -30s expect withdraw
        14m expect ask Standup
        14m30s calendar
        14m30s expect withdraw
        """)
        // Half a minute is no move.
        play([standup], "-10m calendar Standup\n-1m expect ask Standup\n-30s move Standup 30s\n0s yes\n0s expect start Standup")
    }

    @Test func aRuleSetWhileTheQuestionIsOpenTakesItAway() {
        var line = Timeline()
        line.play("0s zoom on\n3s expect ask Zoom")
        var settings = CallWatcher.Settings()
        settings.rules["us.zoom.xos"] = .never
        line.send(.settings(settings))
        line.play("3s expect withdraw\n1m wait")
        #expect(line.got == line.want)
    }

    @Test func theStateIsThereForTheMenu() throws {
        var watcher = CallWatcher()
        #expect(watcher.state == .idle)
        let actions = watcher.handle(.startByHand, at: christmasEve)
        guard case .start(let id, let context) = try #require(actions.first) else { return #expect(Bool(false)) }
        #expect(watcher.state == .starting(id, context))
        #expect(watcher.handle(.recordingStarted(id), at: christmasEve).isEmpty)
        #expect(watcher.state == .recording(id, context))
    }

    @Test func settingsOfAnOlderVersionCanBeRead() throws {
        var settings = CallWatcher.Settings()
        settings.askBefore = 120
        settings.rules = ["us.zoom.xos": .always]
        #expect(try JSONDecoder().decode(CallWatcher.Settings.self, from: JSONEncoder().encode(settings)) == settings)
        #expect(try JSONDecoder().decode(CallWatcher.Settings.self, from: Data(#"{"askBefore": 120, "rules": {"us.zoom.xos": "always"}}"#.utf8)) == settings)
        #expect(try JSONDecoder().decode(CallWatcher.Settings.self, from: Data("{}".utf8)) == CallWatcher.Settings())
    }
}
