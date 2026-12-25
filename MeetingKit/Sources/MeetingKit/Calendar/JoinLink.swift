import Foundation

/// A service that carries calls. The raw value is the name to show.
public enum CallService: String, Codable, Sendable, CaseIterable {
    case zoom = "Zoom"
    case googleMeet = "Google Meet"
    case teams = "Microsoft Teams"
    case webex = "Webex"
    case whereby = "Whereby"
    case jitsi = "Jitsi"
    case goTo = "GoTo Meeting"
    case slack = "Slack"
    case whatsApp = "WhatsApp"
    case faceTime = "FaceTime"
    case signal = "Signal"

    public var name: String { rawValue }

    /// False for a service whose calls only run in its own app.
    var worksInBrowser: Bool { ![.whatsApp, .faceTime, .signal].contains(self) }
    /// True for a service whose calls are in a browser as good as always.
    var onlyInBrowser: Bool { [.googleMeet, .whereby, .jitsi].contains(self) }
}

/// The link with which somebody joins a call.
///
/// Only addresses that are known to open a call are taken. Everything else in an invitation (help pages,
/// lists of telephone numbers, dial-in pages, meeting options) never matches, so there is no list of
/// pages to avoid that could be out of date.
public struct JoinLink: Hashable, Sendable {
    /// The link itself, freed of the wrappers that mail filters put around it.
    public let url: URL
    public let service: CallService
    /// Names the room. The same for two links to the same call, also when only one of them carries the
    /// password or a company's own host name.
    public let room: String

    /// Nil when the address is not known to open a call.
    public init?(_ url: URL) { self.init(address: url.absoluteString) }

    public init?(address: String) {
        guard let found = Self.read(address, depth: 0) else { return nil }
        self = found
    }

    private init(url: URL, service: CallService, room: String) {
        self.url = url
        self.service = service
        self.room = room
    }

    /// The link to join the call of an event. The event's own url counts before the location, and that before
    /// the notes, where a calendar likes to add a link of its own that nobody uses.
    public static func find(url: URL? = nil, location: String? = nil, notes: String? = nil) -> JoinLink? {
        find(in: [url?.absoluteString, location, notes])
    }

    /// The first link to a call in these texts, plain or HTML.
    public static func find(in texts: [String?]) -> JoinLink? {
        for text in texts { if let text, let link = first(in: text) { return link } }
        return nil
    }

    // MARK: finding addresses in a text

    /// Longer than any real link; keeps a hostile text from costing more than reading it once.
    private static let longest = 8_192

    private static func first(in text: String) -> JoinLink? {
        let bytes = withoutForeignSigns(withoutEntities(Array(text.utf8)))
        var start = 0
        for end in 0...bytes.count where end == bytes.count || endsAddress(bytes[end]) {
            if end - start >= 10, let link = inWord(bytes[start..<end]) { return link }
            start = end + 1
        }
        return nil
    }

    private static func endsAddress(_ b: UInt8) -> Bool {
        b <= 0x20 || b == 0x7F || "\"'<>`|\\^{}".utf8.contains(b)
    }

    /// The name of a room may hold a letter such as "ü". Quotation marks, dashes and blanks beyond ASCII end an address
    /// like their ASCII kin, and so does a script that puts no blank between an address and the next word, as in Japanese.
    private static func withoutForeignSigns(_ bytes: [UInt8]) -> [UInt8] {
        guard bytes.contains(where: { $0 >= 0x80 }) else { return bytes }
        var out = String.UnicodeScalarView()
        for sign in String(decoding: bytes, as: UTF8.self).unicodeScalars {
            let isKept = sign.isASCII || (sign.value < 0x0E00 && CharacterSet.alphanumerics.contains(sign))
            out.append(isKept ? sign : " ")
        }
        return Array(String(out).utf8)
    }

    /// One word of the text. It can hold more than the address ("Link:https://...") or two in a row.
    private static func inWord(_ word: ArraySlice<UInt8>) -> JoinLink? {
        var tries = 0
        for i in word.indices.dropLast(9) where word[i] | 0x20 == UInt8(ascii: "h") {
            let head = String(decoding: word[i..<(i + 8)], as: UTF8.self).lowercased()
            guard head == "https://" || head.hasPrefix("http://") else { continue }
            if let link = read(trimmed(word[i...]), depth: 0) { return link }
            tries += 1
            if tries == 8 { return nil }
        }
        // "zoom.us/j/123" without https:// is common where people type the location by hand.
        guard tries == 0, word.count <= longest, let slash = word.firstIndex(of: UInt8(ascii: "/")) else { return nil }
        let front = word[..<slash].lastIndex { !isHostByte($0) }.map { $0 + 1 } ?? word.startIndex
        guard word[front..<slash].contains(UInt8(ascii: ".")) else { return nil }
        // The sign in front counts: in "anna@zoom.us/j/1" the host is not the whole story.
        if front > word.startIndex, word[front - 1] == UInt8(ascii: "@") || word[front - 1] == UInt8(ascii: "/") { return nil }
        return read("https://" + trimmed(word[front...]), depth: 0)
    }

    private static func isHostByte(_ b: UInt8) -> Bool {
        (b | 0x20 >= 0x61 && b | 0x20 <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x2E
    }

    /// Without the full stop or bracket that belongs to the sentence around the address.
    private static func trimmed(_ bytes: ArraySlice<UInt8>) -> String {
        var s = String(decoding: bytes.prefix(longest), as: UTF8.self)
        while let last = s.last {
            if ".,;:!?*".contains(last) { s.removeLast(); continue }
            if last == ")", !s.contains("(") { s.removeLast(); continue }
            if last == "]", !s.contains("[") { s.removeLast(); continue }
            break
        }
        return s
    }

    /// `&amp;` and its like as the signs they stand for: the notes of many invitations are HTML.
    private static func withoutEntities(_ bytes: [UInt8]) -> [UInt8] {
        let and = UInt8(ascii: "&")
        guard bytes.contains(and) else { return bytes }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == and, let end = bytes[i...].prefix(10).firstIndex(of: UInt8(ascii: ";")),
               let sign = sign(String(decoding: bytes[(i + 1)..<end], as: UTF8.self)) {
                out += Array(String(sign).utf8)
                i = end + 1
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return out
    }

    private static func sign(_ entity: String) -> Unicode.Scalar? {
        switch entity.lowercased() {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        case let e where e.hasPrefix("#x"): return UInt32(e.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init)
        case let e where e.hasPrefix("#"): return UInt32(e.dropFirst()).flatMap(Unicode.Scalar.init)
        default: return nil
        }
    }

    // MARK: one address

    private static func read(_ written: String, depth: Int) -> JoinLink? {
        // The way every program can open it: "ü" as %C3%BC.
        let address = written.utf8.allSatisfy { $0 < 0x80 } ? written
            : written.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "!"..."~")) ?? written
        guard depth < 4, address.utf8.count <= longest, var c = URLComponents(string: address),
              let scheme = c.scheme?.lowercased(), scheme == "https" || scheme == "http",
              c.user == nil, c.password == nil, let host = c.host?.lowercased(), !host.isEmpty else { return nil }
        if let (service, room) = room(c, host), !room.isEmpty {
            c.scheme = "https"
            return c.url.map { JoinLink(url: $0, service: service, room: room) }
        }
        for inner in wrapped(c, host, address) { if let link = read(inner, depth: depth + 1) { return link } }
        return nil
    }

    /// Which call the address opens; nil when it opens none.
    private static func room(_ c: URLComponents, _ host: String) -> (CallService, String)? {
        let parts = c.percentEncodedPath.split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
        let low = parts.map { $0.lowercased() }
        let first = low.first ?? "", second = low.count > 1 ? low[1] : ""
        func under(_ domains: String...) -> Bool { domains.contains { host == $0 || host.hasSuffix("." + $0) } }
        func query(_ name: String) -> String? {
            c.queryItems?.first { $0.name.lowercased() == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }

        if under("zoom.us", "zoom.com", "zoomgov.com", "zoom.com.cn") {
            switch first {
            case "j", "w", "s": return isNumber(second) ? (.zoom, second) : nil
            case "my": return (.zoom, second)
            case "wc": return low.dropFirst().first(where: isNumber).map { (.zoom, $0) }
            default: return nil
            }
        }
        if host == "meet.google.com" {
            if first == "lookup" { return (.googleMeet, second) }
            let groups = first.split(separator: "-", omittingEmptySubsequences: false)
            let isCode = groups.count == 3 && groups.allSatisfy { (3...4).contains($0.count) && $0.allSatisfy(\.isLetter) }
            return isCode ? (.googleMeet, first) : nil
        }
        if ["teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft"].contains(host)
            || under("teams.microsoft.us") {
            if first == "meet" { return (.teams, second) }
            // Also what stands in the address bar once the page has opened: the link is then behind the #
            // or in the "url" of the launcher page.
            let all = ["/" + low.joined(separator: "/"), c.fragment ?? "", query("url") ?? ""].joined(separator: " ").lowercased()
            guard let mark = all.range(of: "/l/meetup-join/") else { return nil }
            return (.teams, String(all[mark.upperBound...].prefix { !"/? ".contains($0) }))
        }
        if under("webex.com"), !isInfo(host) {
            if ["meet", "join", "m"].contains(first) { return (.webex, second) }
            if low.last == "j.php" { return query("mtid").map { (.webex, $0.lowercased()) } }
            if low.contains("joinservice") || (first == "webappng" && low.contains("meeting") && !low.contains("register")) {
                return low.last.map { (.webex, $0) }
            }
            return nil
        }
        if under("whereby.com"), !isInfo(host), parts.count == 1 {
            let pages = ["information", "blog", "user", "org", "about", "pricing", "business", "login", "signup",
                         "sign-up", "product", "contact", "download", "embedded", "terms", "privacy"]
            return pages.contains(first) ? nil : (.whereby, (host == "www.whereby.com" ? "whereby.com" : host) + "/" + first)
        }
        if host == "meet.jit.si" || host == "8x8.vc" || (host.hasPrefix("jitsi.") && !["jitsi.org", "jitsi.github.io"].contains(host)) {
            // "static" holds the page with the telephone numbers.
            guard first != "static", low.last?.hasSuffix(".html") == false, host != "8x8.vc" || parts.count > 1 else { return nil }
            return (.jitsi, host + "/" + low.joined(separator: "/"))
        }
        if under("gotomeeting.com"), !isInfo(host) {
            if ["join", "meet"].contains(first) { return (.goTo, second) }
            return host == "app.gotomeeting.com" ? query("meetingid").map { (.goTo, $0) } : nil
        }
        if ["meet.goto.com", "gotomeet.me", "www.gotomeet.me"].contains(host) {
            return ["install", "opener", "help", "system-check"].contains(first) ? nil : (.goTo, first)
        }
        if host == "app.goto.com", ["meeting", "meet"].contains(first) { return (.goTo, second) }
        if under("slack.com"), first == "huddle" { return (.slack, low.dropFirst().joined(separator: "/")) }
        if host == "call.whatsapp.com", ["voice", "video"].contains(first), parts.count > 1 { return (.whatsApp, parts[1]) }
        if host == "facetime.apple.com", first == "join" { return (.faceTime, c.fragment ?? c.query ?? "") }
        if host == "signal.link", first == "call" { return (.signal, c.fragment ?? "") }
        return nil
    }

    private static func isNumber(_ s: String) -> Bool { !s.isEmpty && s.utf8.allSatisfy { $0 >= 48 && $0 <= 57 } }

    /// Hosts of a service that hold pages about it, no calls.
    private static func isInfo(_ host: String) -> Bool {
        ["help", "support", "docs", "status", "community", "developer", "blog"].contains(host.prefix { $0 != "." })
    }

    // MARK: wrappers

    /// The addresses inside an address: mail filters (Outlook, Proofpoint, Barracuda, Cisco, Sophos) and
    /// Google's redirect put their own around every link of an invitation.
    private static func wrapped(_ c: URLComponents, _ host: String, _ address: String) -> [String] {
        if host.hasPrefix("urldefense."), let inner = proofpoint(c, address) { return [inner] }
        var found: [String] = []
        for value in (c.queryItems ?? []).prefix(20).compactMap(\.value) {
            if value.lowercased().hasPrefix("http") {
                found.append(value)
            } else if value.hasPrefix("aHR0c"), let data = decoded64(value) {   // "http" in base 64
                found.append(String(decoding: data, as: UTF8.self))
            }
        }
        // Cisco writes the address behind its own, as part of the path.
        for start in ["/https%3A%2F%2F", "/http%3A%2F%2F"] where c.percentEncodedPath.contains("%") {
            if let mark = address.range(of: start, options: .caseInsensitive),
               let inner = String(address[mark.lowerBound...].dropFirst()).removingPercentEncoding { found.append(inner) }
        }
        return found
    }

    private static func proofpoint(_ c: URLComponents, _ address: String) -> String? {
        if c.path.hasPrefix("/v2/") {
            // Every % is written as -, every / as _.
            return c.queryItems?.first { $0.name == "u" }?.value?
                .replacingOccurrences(of: "-", with: "%").replacingOccurrences(of: "_", with: "/").removingPercentEncoding
        }
        guard c.path.hasPrefix("/v3/"), let open = address.range(of: "/v3/__"),
              let close = address.range(of: "__;", range: open.upperBound..<address.endIndex) else {
            return c.queryItems?.first { $0.name == "u" }?.value
        }
        // A * stands for one sign that is written behind the address in base 64, ** and a letter for a run.
        var signs = decoded64(String(address[close.upperBound...].prefix { $0 != "!" })) ?? Data()
        let runs = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        var out = Data(), rest = address[open.upperBound..<close.lowerBound]
        while let ch = rest.popFirst() {
            guard ch == "*" else { out += Data(String(ch).utf8); continue }
            var count = 1
            if rest.first == "*", let run = rest.dropFirst().first.flatMap({ runs.firstIndex(of: $0) }) {
                count = run + 2
                rest = rest.dropFirst(2)
            }
            out += signs.prefix(count)
            signs = Data(signs.dropFirst(count))
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func decoded64(_ text: String) -> Data? {
        let plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            .prefix { $0 != "=" }
        return Data(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
    }
}
