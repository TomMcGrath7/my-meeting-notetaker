import Foundation
import MeetingTools

exit(await MeetingTools.run(Array(CommandLine.arguments.dropFirst())))
