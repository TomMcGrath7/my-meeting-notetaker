import Foundation

/// One line of an iCalendar file: `DTSTART;TZID=Europe/Berlin:20261224T140000`.
struct ICSProperty {
    let name: String
    let parameters: [String: String]
    let value: String

    /// What is used of a file. Everything else, such as megabytes of attachments, is not even decoded.
    private static let wanted: Set<String> = [
        "BEGIN", "END", "UID", "SUMMARY", "DTSTART", "DTEND", "DURATION", "RRULE", "EXRULE", "RDATE", "EXDATE",
        "RECURRENCE-ID", "SEQUENCE", "STATUS", "METHOD", "LOCATION", "DESCRIPTION", "X-ALT-DESC", "URL", "CONFERENCE",
        "X-GOOGLE-CONFERENCE", "X-MICROSOFT-SKYPETEAMSMEETINGURL", "X-MICROSOFT-CDO-ALLDAYEVENT", "ATTENDEE",
        "ORGANIZER", "X-WR-CALNAME", "TZID", "TZOFFSETFROM", "TZOFFSETTO",
    ]

    init?(_ line: [UInt8]) {
        let colon = UInt8(ascii: ":"), semicolon = UInt8(ascii: ";")
        guard var i = line.firstIndex(where: { $0 == colon || $0 == semicolon }) else { return nil }
        name = String(decoding: line[..<i], as: UTF8.self).trimmingCharacters(in: .whitespaces).uppercased()
        guard Self.wanted.contains(name) else { return nil }

        var parameters: [String: String] = [:], piece: [UInt8] = [], quoted = false
        func keep() {
            let pair = String(decoding: piece, as: UTF8.self).split(separator: "=", maxSplits: 1)
            if pair.count == 2 { parameters[pair[0].uppercased()] = String(pair[1]) }
            piece = []
        }
        if line[i] == semicolon {
            i += 1
            while i < line.count, quoted || line[i] != colon {
                if line[i] == UInt8(ascii: "\"") { quoted.toggle() } else if !quoted, line[i] == semicolon { keep() } else { piece.append(line[i]) }
                i += 1
            }
            keep()
        }
        guard i < line.count else { return nil }
        self.parameters = parameters
        value = String(decoding: line[(i + 1)...], as: UTF8.self)
    }

    /// The value as text: `\n`, `\,`, `\;` and `\\` are written with a backslash in the file.
    var text: String {
        guard value.contains("\\") else { return value }
        var out = "", escaped = false
        for ch in value {
            if escaped {
                out.append(ch == "n" || ch == "N" ? "\n" : ch)
                escaped = false
            } else if ch == "\\" { escaped = true } else { out.append(ch) }
        }
        return out
    }
}

/// `BEGIN:VEVENT` ... `END:VEVENT` with what is inside.
struct ICSComponent {
    let name: String
    var properties: [ICSProperty] = []
    var children: [ICSComponent] = []

    init(name: String) { self.name = name }

    func first(_ name: String) -> ICSProperty? { properties.first { $0.name == name && !$0.value.isEmpty } }
    func all(_ name: String) -> [ICSProperty] { properties.filter { $0.name == name && !$0.value.isEmpty } }

    /// Reads a whole file. `isCut` is true when it stops before its end; an event that is cut in half is left out.
    static func read(_ bytes: [UInt8]) -> (calendar: ICSComponent, isCut: Bool) {
        var open = [ICSComponent(name: "")], tooDeep = 0

        func close() {
            let done = open.removeLast()
            open[open.count - 1].children.append(done)
        }
        func take(_ line: [UInt8]) {
            guard let property = ICSProperty(line) else { return }
            let part = property.value.trimmingCharacters(in: .whitespaces).uppercased()
            switch property.name {
            case "BEGIN":
                // An event without its END does not swallow the next one.
                if part == "VEVENT", let i = open.firstIndex(where: { $0.name == "VEVENT" }) {
                    while open.count > i { close() }
                    tooDeep = 0
                }
                if open.count < 6 { open.append(ICSComponent(name: part)) } else { tooDeep += 1 }
            case "END":
                if tooDeep > 0 { tooDeep -= 1 } else if let i = open.lastIndex(where: { $0.name == part }), i > 0 {
                    while open.count > i { close() }
                }
            default:
                if tooDeep == 0 { open[open.count - 1].properties.append(property) }
            }
        }

        // A long line goes on after a line end and one blank, which may cut a letter of two bytes in half:
        // so the pieces are put together before anything is decoded.
        var line: [UInt8] = []
        // Some programs begin a file with a mark that says how it is written.
        let bytes = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? bytes.dropFirst(3) : bytes[...]
        for piece in bytes.split(separator: UInt8(ascii: "\n")) {
            let piece = piece.last == UInt8(ascii: "\r") ? piece.dropLast() : piece
            if let first = piece.first, first == 0x20 || first == 0x09 {
                line += piece.dropFirst()
            } else {
                take(line)
                line = Array(piece)
            }
        }
        take(line)
        let isCut = open.count > 1
        if let i = open.firstIndex(where: { $0.name == "VEVENT" }) { open.removeSubrange(i...) }
        while open.count > 1 { close() }
        return (open[0], isCut)
    }

    /// Every component of this name, at whatever depth it stands (at most six).
    func every(_ name: String) -> [ICSComponent] {
        children.flatMap { $0.name == name ? [$0] : $0.every(name) }
    }
}

/// How local time and the world's time go together at one place.
enum ICSZone {
    case system(TimeZone)
    /// From a VTIMEZONE in the file: the moments of change in seconds since 1970, in order.
    case changes([(at: Int, from: Int, to: Int)])

    static let utc = ICSZone.changes([])

    /// Seconds to add to UTC at this moment.
    func offset(at moment: Int) -> Int {
        switch self {
        case .system(let zone): return zone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(moment)))
        case .changes(let changes):
            // By halves: this is asked three times for every date, and a file can bring a long list.
            var low = 0, high = changes.count
            while low < high {
                let middle = (low + high) / 2
                if changes[middle].at <= moment { low = middle + 1 } else { high = middle }
            }
            return low > 0 ? changes[low - 1].to : changes.first?.from ?? 0
        }
    }

    /// The moment at which clocks there show this time. A time that is skipped when summer time begins is
    /// taken as if it had not begun yet; one that comes twice when it ends is the first of the two.
    func moment(_ local: Int) -> Int {
        let before = offset(at: local - 86_400), after = offset(at: local + 86_400)
        if offset(at: local - before) == before { return local - before }
        if offset(at: local - after) == after { return local - after }
        return local - before
    }

    /// Names as Outlook and Exchange write them. The table is Unicode's (CLDR, windowsZones).
    static func windows(_ name: String) -> String? { windowsNames[name.lowercased()] }

    private static let windowsNames: [String: String] = {
        var out: [String: String] = [:]
        for line in windowsTable.split(separator: "\n") {
            let pair = line.split(separator: "=")
            out[pair[0].lowercased()] = String(pair[1])
        }
        return out
    }()

    private static let windowsTable = """
    Dateline Standard Time=Etc/GMT+12
    UTC-11=Etc/GMT+11
    Aleutian Standard Time=America/Adak
    Hawaiian Standard Time=Pacific/Honolulu
    Marquesas Standard Time=Pacific/Marquesas
    Alaskan Standard Time=America/Anchorage
    UTC-09=Etc/GMT+9
    Pacific Standard Time (Mexico)=America/Tijuana
    UTC-08=Etc/GMT+8
    Pacific Standard Time=America/Los_Angeles
    US Mountain Standard Time=America/Phoenix
    Mountain Standard Time (Mexico)=America/Mazatlan
    Mountain Standard Time=America/Denver
    Yukon Standard Time=America/Whitehorse
    Central America Standard Time=America/Guatemala
    Central Standard Time=America/Chicago
    Easter Island Standard Time=Pacific/Easter
    Central Standard Time (Mexico)=America/Mexico_City
    Canada Central Standard Time=America/Regina
    SA Pacific Standard Time=America/Bogota
    Eastern Standard Time (Mexico)=America/Cancun
    Eastern Standard Time=America/New_York
    Haiti Standard Time=America/Port-au-Prince
    Cuba Standard Time=America/Havana
    US Eastern Standard Time=America/Indiana/Indianapolis
    Turks And Caicos Standard Time=America/Grand_Turk
    Paraguay Standard Time=America/Asuncion
    Atlantic Standard Time=America/Halifax
    Venezuela Standard Time=America/Caracas
    Central Brazilian Standard Time=America/Cuiaba
    SA Western Standard Time=America/La_Paz
    Pacific SA Standard Time=America/Santiago
    Newfoundland Standard Time=America/St_Johns
    Tocantins Standard Time=America/Araguaina
    E. South America Standard Time=America/Sao_Paulo
    SA Eastern Standard Time=America/Cayenne
    Argentina Standard Time=America/Argentina/Buenos_Aires
    Greenland Standard Time=America/Nuuk
    Montevideo Standard Time=America/Montevideo
    Magallanes Standard Time=America/Punta_Arenas
    Saint Pierre Standard Time=America/Miquelon
    Bahia Standard Time=America/Bahia
    UTC-02=Etc/GMT+2
    Azores Standard Time=Atlantic/Azores
    Cape Verde Standard Time=Atlantic/Cape_Verde
    UTC=Etc/UTC
    Coordinated Universal Time=Etc/UTC
    GMT Standard Time=Europe/London
    Greenwich Standard Time=Atlantic/Reykjavik
    Sao Tome Standard Time=Africa/Sao_Tome
    Morocco Standard Time=Africa/Casablanca
    W. Europe Standard Time=Europe/Berlin
    Central Europe Standard Time=Europe/Budapest
    Romance Standard Time=Europe/Paris
    Central European Standard Time=Europe/Warsaw
    W. Central Africa Standard Time=Africa/Lagos
    Jordan Standard Time=Asia/Amman
    GTB Standard Time=Europe/Bucharest
    Middle East Standard Time=Asia/Beirut
    Egypt Standard Time=Africa/Cairo
    E. Europe Standard Time=Europe/Chisinau
    Syria Standard Time=Asia/Damascus
    West Bank Standard Time=Asia/Hebron
    South Africa Standard Time=Africa/Johannesburg
    FLE Standard Time=Europe/Kiev
    Israel Standard Time=Asia/Jerusalem
    South Sudan Standard Time=Africa/Juba
    Kaliningrad Standard Time=Europe/Kaliningrad
    Sudan Standard Time=Africa/Khartoum
    Libya Standard Time=Africa/Tripoli
    Namibia Standard Time=Africa/Windhoek
    Arabic Standard Time=Asia/Baghdad
    Turkey Standard Time=Europe/Istanbul
    Arab Standard Time=Asia/Riyadh
    Belarus Standard Time=Europe/Minsk
    Russian Standard Time=Europe/Moscow
    E. Africa Standard Time=Africa/Nairobi
    Iran Standard Time=Asia/Tehran
    Arabian Standard Time=Asia/Dubai
    Astrakhan Standard Time=Europe/Astrakhan
    Azerbaijan Standard Time=Asia/Baku
    Russia Time Zone 3=Europe/Samara
    Mauritius Standard Time=Indian/Mauritius
    Saratov Standard Time=Europe/Saratov
    Georgian Standard Time=Asia/Tbilisi
    Volgograd Standard Time=Europe/Volgograd
    Caucasus Standard Time=Asia/Yerevan
    Afghanistan Standard Time=Asia/Kabul
    West Asia Standard Time=Asia/Tashkent
    Ekaterinburg Standard Time=Asia/Yekaterinburg
    Pakistan Standard Time=Asia/Karachi
    Qyzylorda Standard Time=Asia/Qyzylorda
    India Standard Time=Asia/Kolkata
    Sri Lanka Standard Time=Asia/Colombo
    Nepal Standard Time=Asia/Kathmandu
    Central Asia Standard Time=Asia/Bishkek
    Bangladesh Standard Time=Asia/Dhaka
    Omsk Standard Time=Asia/Omsk
    Myanmar Standard Time=Asia/Yangon
    SE Asia Standard Time=Asia/Bangkok
    Altai Standard Time=Asia/Barnaul
    W. Mongolia Standard Time=Asia/Hovd
    North Asia Standard Time=Asia/Krasnoyarsk
    N. Central Asia Standard Time=Asia/Novosibirsk
    Tomsk Standard Time=Asia/Tomsk
    China Standard Time=Asia/Shanghai
    North Asia East Standard Time=Asia/Irkutsk
    Singapore Standard Time=Asia/Singapore
    W. Australia Standard Time=Australia/Perth
    Taipei Standard Time=Asia/Taipei
    Ulaanbaatar Standard Time=Asia/Ulaanbaatar
    Aus Central W. Standard Time=Australia/Eucla
    Transbaikal Standard Time=Asia/Chita
    Tokyo Standard Time=Asia/Tokyo
    North Korea Standard Time=Asia/Pyongyang
    Korea Standard Time=Asia/Seoul
    Yakutsk Standard Time=Asia/Yakutsk
    Cen. Australia Standard Time=Australia/Adelaide
    AUS Central Standard Time=Australia/Darwin
    E. Australia Standard Time=Australia/Brisbane
    AUS Eastern Standard Time=Australia/Sydney
    West Pacific Standard Time=Pacific/Port_Moresby
    Tasmania Standard Time=Australia/Hobart
    Vladivostok Standard Time=Asia/Vladivostok
    Lord Howe Standard Time=Australia/Lord_Howe
    Bougainville Standard Time=Pacific/Bougainville
    Russia Time Zone 10=Asia/Srednekolymsk
    Magadan Standard Time=Asia/Magadan
    Norfolk Standard Time=Pacific/Norfolk
    Sakhalin Standard Time=Asia/Sakhalin
    Central Pacific Standard Time=Pacific/Guadalcanal
    Russia Time Zone 11=Asia/Kamchatka
    New Zealand Standard Time=Pacific/Auckland
    UTC+12=Etc/GMT-12
    Fiji Standard Time=Pacific/Fiji
    Chatham Islands Standard Time=Pacific/Chatham
    UTC+13=Etc/GMT-13
    Tonga Standard Time=Pacific/Tongatapu
    Samoa Standard Time=Pacific/Apia
    Line Islands Standard Time=Pacific/Kiritimati
    """
}
