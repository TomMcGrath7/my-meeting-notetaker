import Foundation
import Testing
@testable import MeetingKit

@Suite struct DetectionKnownAppsTests {
    @Test(arguments: [
        ("us.zoom.xos", "Zoom"), ("us.zoom.caphost", "Zoom"), ("US.Zoom.XOS", "Zoom"),
        ("com.microsoft.teams2", "Microsoft Teams"), ("com.microsoft.teams2.modulehost", "Microsoft Teams"), ("com.microsoft.teams", "Microsoft Teams"),
        ("com.google.Chrome.helper", "Google Chrome"), ("com.google.Chrome.helper.Renderer", "Google Chrome"), ("com.google.Chrome.canary", "Google Chrome"),
        // A page kept as an app of its own is still Chrome.
        ("com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan", "Google Chrome"),
        ("com.apple.WebKit.GPU", "Safari"), ("com.brave.Browser.helper", "Brave"), ("company.thebrowser.browser.helper", "Arc"),
        ("com.tinyspeck.slackmacgap.helper", "Slack"), ("/usr/libexec/avconferenced", "FaceTime"),
        ("net.whatsapp.WhatsApp", "WhatsApp"), ("com.apple.CoreSpeech", "Siri"), ("local.dropmemo", "DropMemo"),
    ])
    func aHelperIsItsApp(id: String, name: String) { #expect(KnownApps.find(id).name == name) }

    @Test func aProgramNobodyKnowsKeepsItsName() {
        let app = KnownApps.find(MicUser(bundleID: "org.example.Talk.helper.Renderer", name: "Talk"))
        #expect(app == KnownApp(id: "org.example.Talk", name: "Talk", kind: .unknown))
        #expect(KnownApps.find("org.example.Talk").id == app.id)
        #expect(KnownApps.find("/opt/bin/sox") == KnownApp(id: "sox", name: "sox", kind: .unknown))
        // The beginning of a name is not enough.
        #expect(KnownApps.find("com.google.ChromeRemote").kind == .unknown)
        #expect(KnownApps.find("us").kind == .unknown)
        #expect(!KnownApps.find("").name.contains("Zoom"))
    }

    @Test func dictationAndRecordersAreNoCalls() {
        for id in ["com.apple.Siri", "com.superduper.superwhisper", "com.apple.VoiceMemos", "com.obsproject.obs-studio", "com.hyprnote.stable"] {
            #expect(KnownApps.find(id).kind == .never, "\(id)")
        }
        #expect(KnownApps.find("us.zoom.xos").kind == .call)
        #expect(KnownApps.find("org.whispersystems.signal-desktop").kind == .messenger)
        #expect(KnownApps.find("org.mozilla.firefox").kind == .browser)
    }

    @Test func aServiceLeadsToItsApp() {
        #expect(KnownApps.app(for: .zoom)?.id == "us.zoom.xos")
        #expect(KnownApps.app(for: .googleMeet) == nil)
    }
}
