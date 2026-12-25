// swift-tools-version: 6.0
//
// MeetingKit: the live side of the note taker. The core (MeetingKit, MeetingTools, the `meetings`
// command) builds and is tested on Linux and macOS. MeetingMac and MeetingApp hold everything that
// needs a Mac; on Linux only the rules of MeetingMac are built, and MeetingApp is a stub, so `swift build` and
// `swift test` stay green there.

import PackageDescription

// The box that runs the tests has the SQLite library but not its developer files, so there is no
// plain `libsqlite3.so` to link to. macOS links the system library the normal way.
#if os(Linux)
let sqliteLink: [LinkerSetting] = [.unsafeFlags(["-l:libsqlite3.so.0"])]
#else
let sqliteLink: [LinkerSetting] = [.linkedLibrary("sqlite3")]
#endif

// A program without a bundle keeps its Info.plist inside itself. macOS reads the reasons for its permissions there.
let plist = LinkerSetting.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                                       "-Xlinker", "\(Context.packageDirectory)/Sources/meetings/Info.plist"], .when(platforms: [.macOS]))

let package = Package(
    name: "MeetingKit",
    platforms: [.macOS("14.4")],
    products: [
        .library(name: "MeetingKit", targets: ["MeetingKit"]),
        .executable(name: "meetings", targets: ["meetings"]),
        .executable(name: "MeetingApp", targets: ["MeetingApp"]),
    ],
    targets: [
        .target(name: "CSQLite", linkerSettings: sqliteLink),
        .target(name: "MeetingKit", dependencies: ["CSQLite"]),
        .target(name: "MeetingTools", dependencies: ["MeetingKit"]),
        .executableTarget(name: "meetings", dependencies: ["MeetingTools", "MeetingKit", "MeetingMac"], exclude: ["Info.plist"],
                          linkerSettings: [plist]),
        // Swift 5 mode: Core Audio and AppKit callbacks predate strict concurrency.
        .target(name: "MeetingMac", dependencies: ["MeetingKit"], exclude: ["Signing.md"],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "MeetingApp", dependencies: ["MeetingKit", "MeetingMac", "MeetingTools"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "MeetingKitTests", dependencies: ["MeetingKit"]),
        .testTarget(name: "MeetingToolsTests", dependencies: ["MeetingTools", "MeetingKit"]),
        .testTarget(name: "MeetingMacTests", dependencies: ["MeetingMac", "MeetingKit"],
                    swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
