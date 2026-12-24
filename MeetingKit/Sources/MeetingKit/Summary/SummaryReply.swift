import Foundation

/// Reads what the model wrote. It forgives the form (small models add bold, numbers, tables and headings
/// in their own language) but not the content: pointers to lines that do not exist and names nobody
/// said are taken out and counted.
struct SummaryReply {
    /// The numbers the model was shown.
    let lineIDs: Set<Int>
    let names: KnownNames
    /// Who spoke each line (folded), and whether that is a guess.
    let speakers: [Int: (name: String, unsure: Bool)]

    private enum Section { case about, decisions, actions, questions, other }

    func read(_ text: String) -> Summary {
        var out = Summary()
        var section: Section?, known = false, unknownHeading = ""
        var about: [String] = [], before: [String] = []
        var rows: [(Section, String)] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = one(String(raw))
            if line.isEmpty || line.hasPrefix("```") || (line.count > 2 && line.allSatisfy { "-*_= ".contains($0) }) { continue }
            if let (found, rest) = Self.heading(line) {
                section = found
                known = true
                if rest.isEmpty { continue }
                line = rest
            } else if line.hasPrefix("#") {
                section = .other
                unknownHeading = Self.withoutBars(line.trimmingCharacters(in: CharacterSet(charactersIn: "#*: ")))
                continue
            }
            switch section {
            case nil: before.append(line)
            case .about: about.append(line)
            case let kind?:
                if line.hasPrefix("|"), line.allSatisfy({ "|-: ".contains($0) }) {
                    if rows.last?.0 == kind { rows.removeLast() }  // The rule under a table's head.
                } else if raw.first?.isWhitespace == true, !Self.isBullet(line), let last = rows.indices.last, rows[last].0 == kind {
                    rows[last].1 += " " + line
                } else {
                    rows.append((kind, kind == .other && !unknownHeading.isEmpty ? "\(unknownHeading): \(Self.withoutBullet(line))" : line))
                }
            }
        }
        guard known else {
            let (kept, _, removed) = checked(text)
            out.plain = kept.trimmingCharacters(in: .whitespacesAndNewlines)
            out.removedPointers = removed
            return out
        }
        // "Here is the summary:" is not part of it; whole sentences in front of the first heading are.
        if about.isEmpty { about = before.filter { !$0.hasSuffix(":") } }
        func count(_ text: String) -> (String, [Int]) {
            let (kept, ids, removed) = checked(text)
            out.removedPointers += removed
            return (kept, ids)
        }
        out.about = count(about.map(Self.withoutBullet).filter { !Self.isNothing($0) }.joined(separator: " ")).0
        for (kind, row) in rows {
            let bare = Self.withoutBullet(row)
            let (_, ids, removed) = checked(bare)
            out.removedPointers += removed
            let rest = Self.withoutPointers(bare)
            if Self.isNothing(rest) { continue }
            switch kind {
            case .actions: out.actions.append(action(rest, ids, &out.removedNames))
            case .decisions: out.decisions.append(.init(text: Self.withoutBars(rest), lines: ids))
            case .questions: out.questions.append(.init(text: Self.withoutBars(rest), lines: ids))
            case .other, .about: out.alsoNoted.append(.init(text: Self.withoutBars(rest), lines: ids))
            }
        }
        return out
    }

    private func action(_ text: String, _ ids: [Int], _ removedNames: inout [String]) -> Summary.Action {
        var cells = text.components(separatedBy: "|").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " *_")) }
        while cells.count > 1, cells.first == "" { cells.removeFirst() }
        while cells.count > 1, cells.last == "" { cells.removeLast() }
        var who: String?, due: String?, what = cells[0]
        if cells.count > 1 {
            who = cells[0]
            what = cells[1]
            due = cells.dropFirst(2).joined(separator: ", ")
        } else if let colon = what.firstIndex(of: ":"), names.isPerson(String(what[..<colon])) {
            who = String(what[..<colon])
            what = String(what[what.index(after: colon)...])
        }
        func said(_ s: String?) -> String? {
            guard let s = s?.trimmingCharacters(in: CharacterSet(charactersIn: " *_.,;")), !Self.isUnknown(s) else { return nil }
            return s
        }
        what = what.trimmingCharacters(in: CharacterSet(charactersIn: " *_"))
        who = said(who)
        if let name = who, !names.knows(name) {
            if !removedNames.contains(name) { removedNames.append(name) }
            who = nil
        }
        // The name is a guess when every line this person spoke, of those the action rests on, is marked so.
        let own = ids.compactMap { speakers[$0] }.filter { $0.name == who.map(fold) }
        return Summary.Action(who: who, isUnsure: !own.isEmpty && own.allSatisfy(\.unsure), what: what, due: said(due), lines: ids)
    }

    // MARK: headings and bullets

    private static let headings: [String: Section] = {
        let known: [(Section, [String])] = [
            (.about, ["about", "summary", "overview", "zusammenfassung", "uberblick", "worum es ging", "samenvatting", "overzicht",
                      "waar het over ging", "resumen", "acerca de", "sobre", "resume", "a propos", "riassunto", "sintesi", "resumo"]),
            (.decisions, ["decisions", "decision", "key decisions", "decisions made", "entscheidungen", "entscheidung", "beschlusse",
                          "besluiten", "beslissingen", "decisiones", "acuerdos", "decisioni", "decisoes"]),
            (.actions, ["actions", "action", "action items", "next steps", "tasks", "to do", "todo", "to dos", "aufgaben", "massnahmen",
                        "maßnahmen", "aktionen", "nachste schritte", "actiepunten", "acties", "taken", "vervolgstappen", "acciones",
                        "tareas", "proximos pasos", "azioni", "tarefas", "acoes"]),
            (.questions, ["questions", "question", "open questions", "open points", "offene fragen", "offene punkte", "fragen",
                          "open vragen", "vragen", "openstaande vragen", "preguntas", "preguntas abiertas", "questions ouvertes",
                          "domande", "domande aperte", "perguntas", "perguntas em aberto"]),
        ]
        return Dictionary(known.flatMap { section, names in names.map { ($0, section) } }, uniquingKeysWith: { a, _ in a })
    }()

    /// `## **Decisions:**`, `2. DECISIONS`, `About: The team ...`. The rest of the line comes back too.
    private static func heading(_ line: String) -> (Section, String)? {
        func plain(_ s: some StringProtocol) -> String {
            fold(s.trimmingCharacters(in: CharacterSet(charactersIn: "#*_-:=.()[]0123456789 \t")))
        }
        if let section = headings[plain(line)] { return (section, "") }
        guard let colon = line.firstIndex(of: ":"), let section = headings[plain(line[..<colon])] else { return nil }
        return (section, line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " *_")))
    }

    private static func isBullet(_ line: String) -> Bool { withoutBullet(line) != line }

    static func withoutBullet(_ line: String) -> String {
        var rest = line[...]
        func skipSpaces() { while rest.first?.isWhitespace == true { rest.removeFirst() } }
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        if let sign = rest.first, "-*•–—·".contains(sign), rest.dropFirst().first?.isWhitespace == true {
            rest.removeFirst()
        } else if !digits.isEmpty, digits.count < 4, let after = rest.dropFirst(digits.count).first, ".)".contains(after),
                  rest.dropFirst(digits.count + 1).first?.isWhitespace == true {
            rest = rest.dropFirst(digits.count + 1)
        }
        skipSpaces()
        for box in ["[ ]", "[x]", "[X]"] where rest.hasPrefix(box) { rest = rest.dropFirst(3) }
        skipSpaces()
        return String(rest)
    }

    private static func withoutBars(_ s: String) -> String {
        s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private static func isUnknown(_ s: String) -> Bool {
        let bare = fold(s).trimmingCharacters(in: CharacterSet(charactersIn: "-–—?.()/* "))
        return bare.isEmpty || ["none", "n/a", "na", "unknown", "unclear", "not clear", "not said", "not specified", "not mentioned",
                                "no date", "tbd", "keine", "kein", "unbekannt", "unklar", "offen", "nicht genannt", "geen", "onbekend",
                                "niet genoemd", "ninguno", "ninguna", "desconocido", "no dicho", "sin fecha", "aucun", "aucune"].contains(bare)
    }

    /// "none", "No decisions were made.", "Keine Entscheidungen".
    private static func isNothing(_ s: String) -> Bool {
        if isUnknown(s.replacingOccurrences(of: "|", with: "")) { return true }
        let w = words(s)
        // The example of the prompt, copied.
        if ["what was decided", "who what by when", "what stayed open"].contains(w.joined(separator: " ")) { return true }
        return w.count <= 6 && ["no", "none", "keine", "geen", "ninguna", "ninguno", "aucune", "aucun", "nessuna", "nenhuma"].contains(w[0])
            && w.dropFirst().contains { word in ["decision", "entscheid", "beschl", "beslis", "beslu", "action", "aufgab", "actie", "accion", "tarea",
                                                 "question", "frage", "vrage", "pregunt", "item", "punkt", "punt"].contains { word.hasPrefix($0) } }
    }

    // MARK: pointers

    /// The text with only the pointers that hold, in one spelling; which those are; how many were removed.
    private func checked(_ text: String) -> (String, [Int], Int) {
        var out = "", kept: [Int] = [], removed = 0, from = text.startIndex
        for (range, ids) in Self.pointers(in: text) {
            let good = ids.filter(lineIDs.contains)
            removed += ids.count - good.count
            for id in good where !kept.contains(id) { kept.append(id) }
            out += text[from..<range.lowerBound]
            if !good.isEmpty { out += "[\(good.map(String.init).joined(separator: ", "))]" }
            from = range.upperBound
        }
        return (Self.tidy(out + text[from...]), kept.sorted(), removed)
    }

    static func withoutPointers(_ text: String) -> String {
        var out = "", from = text.startIndex
        for (range, _) in pointers(in: text) { out += text[from..<range.lowerBound]; from = range.upperBound }
        return tidy(out + text[from...])
    }

    private static func tidy(_ s: String) -> String {
        var s = s
        while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
        for mark in [".", ",", ";"] { s = s.replacingOccurrences(of: " \(mark)", with: mark) }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: " ,;"))
    }

    /// `[12]`, `[12, 14]`, `[12-14]`, `[line 12]`, `[12][14]`. Other brackets are left alone.
    static func pointers(in text: String) -> [(Range<String.Index>, [Int])] {
        var out: [(Range<String.Index>, [Int])] = [], from = text.startIndex
        while let open = text[from...].firstIndex(of: "["), let close = text[open...].firstIndex(of: "]") {
            let after = text.index(after: close)
            if let ids = numbers(text[text.index(after: open)..<close]) {
                out.append((open..<after, ids))
                from = after
            } else {
                from = text.index(after: open)
            }
        }
        return out
    }

    private static let pointerWords: Set<String> = ["line", "lines", "zeile", "zeilen", "regel", "regels", "linea", "lineas", "ligne", "lignes",
                                                    "and", "und", "en", "y", "et"]

    private static func numbers(_ inside: Substring) -> [Int]? {
        var ids: [Int] = []
        for token in inside.split(whereSeparator: { ", ;&#".contains($0) }) {
            if pointerWords.contains(token.lowercased()) || token.contains(":") && token.allSatisfy({ $0.isNumber || $0 == ":" }) { continue }
            let ends = token.split(whereSeparator: { "-–".contains($0) })
            guard (1...2).contains(ends.count), ends.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return nil }
            // A number too large for a line is a pointer all the same, to a line that is not there.
            let n = ends.map { Int($0) ?? Int.max }
            if n.count == 2, n[0] < n[1], n[1] - n[0] <= 30 { ids += n[0]...n[1] } else { ids += n }
        }
        return ids.isEmpty ? nil : ids
    }
}

/// Which names a summary may use: the people of the meeting and every word that was said in it.
struct KnownNames {
    private let people: Set<String>
    private let said: Set<String>

    init(_ meeting: Meeting, _ lines: [TranscriptLine]) {
        let names = meeting.people.map(\.name) + lines.map(\.speaker)
        people = Set(names.flatMap { [fold($0)] + words($0).prefix(1) })
        said = Set((names + [meeting.title] + lines.map(\.text)).flatMap(words))
    }

    func isPerson(_ name: String) -> Bool { people.contains(fold(name.trimmingCharacters(in: CharacterSet(charactersIn: " *_")))) }

    func knows(_ name: String) -> Bool {
        let parts = words(name).filter { !["and", "und", "en", "y", "et", "not", "certain"].contains($0) }
        return !parts.isEmpty && parts.allSatisfy(said.contains)
    }
}
