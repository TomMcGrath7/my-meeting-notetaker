import Testing
@testable import MeetingTools

@Test func versionIsSet() { #expect(!MeetingTools.version.isEmpty) }
