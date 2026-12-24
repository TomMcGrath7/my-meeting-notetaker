import Foundation

/// A program that can use the microphone, with all its helpers taken as one.
public struct KnownApp: Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Uses the microphone for calls and little else: Zoom, Teams, FaceTime.
        case call
        /// Makes calls, and records voice messages: WhatsApp, Signal.
        case messenger
        /// Can hold any call that runs on a web page, and any other page that listens.
        case browser
        /// Listens, but never to a call: dictation, recorders, other note takers, this app itself.
        case never
        case unknown
    }

    /// One bundle id for the app and its helpers. The key of `CallWatcher.Settings.rules`.
    public var id: String
    public var name: String
    public var kind: Kind
    /// The service whose calls run in this app; nil for a browser, which can hold several.
    public var service: CallService?

    public init(id: String, name: String, kind: Kind, service: CallService? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.service = service
    }
}

/// Which app a bundle id belongs to.
public enum KnownApps {
    /// Helpers count as their app (`com.google.Chrome.helper` is Chrome), in any mix of capitals. A program
    /// that is not known gets the kind `unknown` and keeps its own name.
    public static func find(_ bundleID: String, name: String? = nil) -> KnownApp {
        // Some system programs have no bundle id, only a path.
        let id = bundleID.hasPrefix("/") ? String(bundleID.split(separator: "/").last ?? "") : bundleID
        var key = id.lowercased()[...]
        if let own = Bundle.main.bundleIdentifier?.lowercased(), key == own || key.hasPrefix(own + ".") {
            return KnownApp(id: id, name: name ?? id, kind: .never)
        }
        while !key.isEmpty {
            if let app = table[String(key)] { return app }
            key = key.lastIndex(of: ".").map { key[..<$0] } ?? ""
        }
        // An unknown app with helpers is still one app.
        let main = id.range(of: ".helper", options: .caseInsensitive).map { String(id[..<$0.lowerBound]) } ?? id
        return KnownApp(id: main.isEmpty ? bundleID : main, name: name ?? main, kind: .unknown)
    }

    public static func find(_ user: MicUser) -> KnownApp { find(user.bundleID, name: user.name) }

    /// The app that carries the calls of this service; nil when they run in a browser.
    static func app(for service: CallService) -> KnownApp? { all.first { $0.0.service == service }?.0 }

    private static let table: [String: KnownApp] = {
        var out: [String: KnownApp] = [:]
        for (app, others) in all { for id in [app.id] + others { out[id.lowercased()] = app } }
        return out
    }()

    /// Each app with the other bundle ids it goes by. Everything that begins with one of them and a full
    /// stop belongs to it too.
    private static let all: [(KnownApp, [String])] = [
        call("us.zoom.xos", "Zoom", .zoom, "us.zoom"),
        call("com.microsoft.teams2", "Microsoft Teams", .teams, "com.microsoft.teams"),
        call("Cisco-Systems.Spark", "Webex", .webex, "com.cisco.webexmeetingsapp", "com.webex.meetingmanager", "com.cisco.webex"),
        call("com.tinyspeck.slackmacgap", "Slack", .slack),
        call("com.logmein.GoToMeeting", "GoTo Meeting", .goTo),
        call("com.hnc.Discord", "Discord", nil, "com.hnc.DiscordPTB", "com.hnc.DiscordCanary"),
        // macOS runs FaceTime's sound, and that of calls taken over from an iPhone, in a program of its own.
        call("com.apple.FaceTime", "FaceTime", .faceTime, "com.apple.avconferenced", "avconferenced"),
        call("com.apple.mobilephone", "Phone", nil, "com.apple.TelephonyUtilities"),
        call("com.microsoft.SkypeForBusiness", "Skype for Business", nil),
        call("com.amazon.Amazon-Chime", "Amazon Chime", nil),
        call("com.tencent.meeting", "Tencent Meeting", nil, "com.tencent.tencentmeeting"),
        call("ru.yandex.desktop.telemost", "Telemost", nil),

        messenger("net.whatsapp.WhatsApp", "WhatsApp", .whatsApp),
        messenger("org.whispersystems.signal-desktop", "Signal", .signal),
        messenger("ru.keepcoder.Telegram", "Telegram", nil, "com.tdesktop.Telegram", "org.telegram.desktop"),
        messenger("com.facebook.archon", "Messenger", nil),
        messenger("com.viber.osx", "Viber", nil),
        messenger("jp.naver.line.mac", "LINE", nil),
        messenger("com.tencent.xinWeChat", "WeChat", nil),
        messenger("com.kakao.KakaoTalkMac", "KakaoTalk", nil),

        browser("com.google.Chrome", "Google Chrome"),
        // Every app that shows web pages with Apple's engine uses this one; as good as always it is Safari.
        browser("com.apple.Safari", "Safari", "com.apple.WebKit.GPU", "com.apple.SafariTechnologyPreview"),
        browser("org.mozilla.firefox", "Firefox", "org.mozilla.plugincontainer", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly"),
        browser("com.microsoft.edgemac", "Microsoft Edge"),
        browser("com.brave.Browser", "Brave"),
        browser("company.thebrowser.Browser", "Arc"),
        browser("company.thebrowser.dia", "Dia"),
        browser("com.vivaldi.Vivaldi", "Vivaldi"),
        browser("com.operasoftware.Opera", "Opera", "com.operasoftware.OperaGX", "com.operasoftware.OperaDeveloper"),
        browser("app.zen-browser.zen", "Zen"),
        browser("ai.perplexity.comet", "Comet"),
        browser("org.chromium.Chromium", "Chromium"),
        browser("com.kagi.kagimacOS", "Orion"),
        browser("com.duckduckgo.macos.browser", "DuckDuckGo"),
        browser("net.waterfox.waterfox", "Waterfox"),
        browser("org.mozilla.librewolf", "LibreWolf"),
        browser("net.imput.helium", "Helium"),

        // Siri, dictation and sounds of the system.
        never("com.apple.Siri", "Siri", "com.apple.assistantd", "assistantd", "com.apple.CoreSpeech", "com.apple.corespeechd",
              "corespeechd", "corespeechd_system", "com.apple.campo"),
        never("com.apple.SpeechRecognitionCore", "Dictation", "com.apple.speech", "com.apple.inputmethod.ironwood"),
        never("com.apple.systempreferences", "System Settings", "com.apple.Sound-Settings.extension"),
        never("com.prakashjoshipax.VoiceInk", "VoiceInk"),
        never("com.superduper.superwhisper", "superwhisper"),
        never("com.electron.wispr-flow", "Wispr Flow"),
        never("com.electron.aqua-voice", "Aqua Voice"),
        never("com.seewillow.WillowMac", "Willow"),
        never("com.goodsnooze.macwhisper", "MacWhisper"),
        // Recorders and music.
        never("com.apple.VoiceMemos", "Voice Memos"),
        never("com.apple.QuickTimePlayerX", "QuickTime Player"),
        never("com.apple.screencaptureui", "Screenshot", "com.apple.screenshot.launcher"),
        never("com.apple.garageband10", "GarageBand"),
        never("com.apple.logic10", "Logic Pro"),
        never("com.obsproject.obs-studio", "OBS"),
        never("com.loom.desktop", "Loom"),
        never("com.timpler.screenstudio", "Screen Studio"),
        never("so.cap.desktop", "Cap"),
        never("pl.maketheweb.cleanshotx", "CleanShot X", "com.getcleanshot.app-setapp"),
        never("com.wulkano.kap", "Kap"),
        never("net.telestream.screenflow10", "ScreenFlow"),
        never("com.techsmith.camtasia", "Camtasia", "com.techsmith.camtasia2024"),
        never("com.TechSmith.Snagit", "Snagit", "com.TechSmith.Snagit2024"),
        never("com.descript.beachcube", "Descript"),
        // Assistants and other note takers, our own memo app among them.
        never("com.openai.chat", "ChatGPT", "com.openai.codex"),
        never("com.anthropic.claudefordesktop", "Claude"),
        never("com.raycast.macos", "Raycast"),
        never("local.dropmemo", "DropMemo"),
        never("com.hyprnote", "Anarlog"),
        never("me.samat.amanu", "amanu"),
        never("com.meetingtranscriber", "Meeting Transcriber", "app.meetingtranscriber"),
    ]

    private static func call(_ id: String, _ name: String, _ service: CallService?, _ others: String...) -> (KnownApp, [String]) {
        (KnownApp(id: id, name: name, kind: .call, service: service), others)
    }
    private static func messenger(_ id: String, _ name: String, _ service: CallService?, _ others: String...) -> (KnownApp, [String]) {
        (KnownApp(id: id, name: name, kind: .messenger, service: service), others)
    }
    private static func browser(_ id: String, _ name: String, _ others: String...) -> (KnownApp, [String]) {
        (KnownApp(id: id, name: name, kind: .browser), others)
    }
    private static func never(_ id: String, _ name: String, _ others: String...) -> (KnownApp, [String]) {
        (KnownApp(id: id, name: name, kind: .never), others)
    }
}
