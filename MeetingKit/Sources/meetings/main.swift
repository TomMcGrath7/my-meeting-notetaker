import Foundation
import MeetingTools
#if os(macOS)
import MeetingKit
import MeetingMac

let devices: Devices? = Devices(
    sound: { CallSound() },
    microphone: {
        let use = MicUse()
        return (use, use.endedCalls)
    },
    calendar: {
        _ = await Permission.calendar.request()
        return MacCalendar { JoinLink.find(url: $0, location: $1, notes: $2)?.url }
    })
#else
let devices: Devices? = nil
#endif

exit(await MeetingTools.run(Array(CommandLine.arguments.dropFirst()), devices: devices))
