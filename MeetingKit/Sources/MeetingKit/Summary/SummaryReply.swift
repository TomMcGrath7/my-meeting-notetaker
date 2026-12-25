import Foundation

/// Reads what the model wrote. It forgives the form (small models add bold, numbers, tables and headings
/// in their own language) but not the content: pointers to lines that do not exist, and people for a task
/// whom nobody named, are taken out and counted.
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
                unknownHeading = ""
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
                if line.hasPrefix("|"), line.contains("--"), line.allSatisfy({ "|-: ".contains($0) }) {
                    if rows.last?.0 == kind { rows.removeLast() }  // The rule under a table's head.
                } else if raw.first?.isWhitespace == true, !line.hasPrefix("|"), !Self.isBullet(line), let last = rows.indices.last, rows[last].0 == kind {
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
        // The bars at the edges of a table are no cells. An empty first cell is one: nobody took the task.
        if cells.count > 2, text.hasPrefix("|"), text.hasSuffix("|") {
            cells = Array(cells.dropFirst().dropLast())
        } else if cells.count > 1, cells[0].isEmpty, cells.count > 3 || names.isPerson(cells[1]) {
            cells.removeFirst()
        }
        while cells.count > 1, cells.last == "" { cells.removeLast() }
        var who: String?, due: String?, what = cells[0]
        if cells.count > 2 {
            who = cells[0]
            what = cells[1]
            due = cells.dropFirst(2).joined(separator: ", ")
        } else if cells.count == 2 {
            // Who and what, or what and when. Without a name in front nothing is said about which is which.
            if Self.isUnknown(cells[0]) || names.isPerson(cells[0]) {
                who = cells[0]
                what = cells[1]
            } else {
                what = cells.filter { !Self.isUnknown($0) }.joined(separator: ", ")
            }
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
            if !KnownNames.looksLikeOne(name) {
                what = "\(name), \(what)"  // Not a person but a part of the task, in the wrong cell.
            } else if !removedNames.contains(name) {
                removedNames.append(name)
            }
            who = nil
        }
        // The name is a guess when every line this person spoke, of those the action rests on, is marked so.
        // When none of them is by somebody of that name, it takes a doubt about all of them.
        let spoke = ids.compactMap { speakers[$0] }, own = spoke.filter { KnownNames.isSame($0.name, who ?? "") }
        let isUnsure = who != nil && !spoke.isEmpty && (own.isEmpty ? spoke : own).allSatisfy(\.unsure)
        return Summary.Action(who: who, isUnsure: isUnsure, what: what, due: said(due), lines: ids)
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
            // The notes on the parts of a long meeting have it, so a model may copy it.
            (.other, ["also", "also noted"]),
        ]
        return Dictionary(known.flatMap { section, names in names.map { ($0, section) } }, uniquingKeysWith: { a, _ in a })
    }()

    /// `## **Decisions:**`, `2. DECISIONS`, `About: The team ...`. The rest of the line comes back too.
    private static func heading(_ line: String) -> (Section, String)? {
        func plain(_ s: some StringProtocol) -> String {
            fold(s.trimmingCharacters(in: CharacterSet(charactersIn: "#*_-:=.()[]0123456789 \t")))
        }
        if let section = headings[plain(line)] { return (section, "") }
        guard let colon = line.firstIndex(of: ":"), let section = headings[plain(line[..<colon])], section != .other else { return nil }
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
        let bare = fold(s).trimmingCharacters(in: CharacterSet(charactersIn: "-–—?.()/*_ "))
        return bare.isEmpty || ["none", "n/a", "na", "unknown", "unclear", "not clear", "not said", "not specified", "not mentioned",
                                "no date", "tbd", "keine", "kein", "unbekannt", "unklar", "offen", "nicht genannt", "geen", "onbekend",
                                "niet genoemd", "ninguno", "ninguna", "desconocido", "no dicho", "sin fecha", "aucun", "aucune"].contains(bare)
    }

    /// "none", "No decisions were made.", "None mentioned", "Keine offenen Fragen", or a line without a single
    /// word, like "…". Every word has to say nothing: "No decision on the budget" is worth keeping.
    private static func isNothing(_ s: String) -> Bool {
        if isUnknown(s.replacingOccurrences(of: "|", with: "")) { return true }
        let w = words(s)
        // The example of the prompt, copied.
        if w.isEmpty || ["what was decided", "who what by when", "what stayed open"].contains(w.joined(separator: " ")) { return true }
        // "in this meeting" may follow. Without the "in" it is a part of what is said: "No meeting".
        let first = w.prefix { !["in", "im", "en", "em"].contains($0) }
        func isHollow(_ word: String) -> Bool { noWords.contains(word) || fillers.contains(word) || hollow.contains { word.hasPrefix($0) } }
        return first.contains(where: noWords.contains) && first.allSatisfy(isHollow) && w.dropFirst(first.count).allSatisfy { isHollow($0) || places.contains($0) }
    }

    private static let noWords: Set<String> = ["no", "none", "nothing", "kein", "keine", "keinen", "nichts", "geen", "niets", "ningun", "ninguna", "ninguno",
                                               "nada", "aucun", "aucune", "rien", "nessun", "nessuna", "niente", "nenhum", "nenhuma"]
    private static let fillers: Set<String> = ["there", "were", "was", "are", "is", "have", "has", "been", "any", "made", "taken", "open", "new", "or", "at", "all", "yet", "further",
                                               "es", "gab", "gibt", "wurde", "wurden", "sind", "offene", "offenen", "er", "zijn", "werden", "se", "hay", "han",
                                               "abiertas", "ouverte", "ouvertes", "aperta", "aperte", "aberto"]
    /// How the words begin that only repeat the heading or mean "said".
    private static let hollow = ["decision", "decided", "entscheid", "beschl", "beslis", "beslu", "action", "aktion", "aufgab", "actie", "accion", "azion", "tarea", "tarefa", "task",
                                 "question", "frage", "vrage", "pregunt", "domand", "pergunt", "item", "punkt", "punt", "mention", "identif", "stated", "noted", "recorded", "discussed",
                                 "specified", "assigned", "agreed", "raised", "asked", "remain", "explicit", "genannt", "erwahnt", "getroffen", "besprochen", "vereinbart",
                                 "festgehalten", "genoemd", "genomen", "vermeld", "besproken", "mencionad", "tomad", "menzionat", "mencionat"]
    private static let places: Set<String> = ["in", "im", "en", "em", "of", "this", "the", "part", "meeting", "transcript", "diesem", "teil", "dit", "deel", "esta", "parte", "reunion"]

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

/// Which names a summary may use: the people of the meeting and every word that was said in it or that the
/// owner typed.
struct KnownNames {
    private let people: Set<String>
    private let said: Set<String>

    init(_ meeting: Meeting, _ lines: [TranscriptLine], notes: String? = nil) {
        let names = meeting.people.map(\.name) + lines.map(\.speaker)
        people = Set(names.flatMap(words))
        said = Set((names + [meeting.title, meeting.app ?? "", notes ?? ""] + lines.map(\.text)).flatMap(words))
    }

    private static let joining: Set<String> = ["and", "und", "en", "y", "et", "e", "not", "certain"]
    private static func parts(_ name: String) -> [String] { words(name).filter { !joining.contains($0) } }

    func isPerson(_ name: String) -> Bool {
        let parts = Self.parts(name)
        return !parts.isEmpty && parts.allSatisfy(people.contains)
    }

    func knows(_ name: String) -> Bool {
        let parts = Self.parts(name)
        return !parts.isEmpty && parts.allSatisfy(said.contains)
    }

    /// Models shorten names: "Anna" is "Anna Example".
    static func isSame(_ a: String, _ b: String) -> Bool {
        let a = Set(parts(a)), b = Set(parts(b))
        return !a.isEmpty && !b.isEmpty && (a.isSubset(of: b) || b.isSubset(of: a))
    }

    /// "Charlotte Dupont", not "renegotiate parking".
    static func looksLikeOne(_ s: String) -> Bool {
        s.split(whereSeparator: \.isWhitespace).allSatisfy { $0.first?.isUppercase == true || joining.contains(fold(String($0))) }
    }

    private static let datesAndDays = Set(MeetingLanguage.allCases.flatMap { language in
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: language.rawValue)
        return (calendar.monthSymbols + calendar.weekdaySymbols).flatMap(words)
    })

    /// Names the model may have made up: words with a capital letter inside of a sentence that nobody said.
    /// The first word of a sentence has its capital from there, so it counts only together with the next.
    /// Where all nouns have one (`nouns`), it takes two in a row. This misses some and finds some that are no
    /// names, so it is good for a remark and not for taking anything out.
    func unheard(in text: String, nouns: Bool) -> [String] {
        var out: [String] = [], run: [String] = [], inside = 0, isStart = true
        func end() {
            if inside >= (nouns ? 2 : 1) { out.append(run.joined(separator: " ")) }
            run = []
            inside = 0
        }
        for token in text.split(whereSeparator: \.isWhitespace) {
            if let mark = token.first, "\"'“„«‘".contains(mark) { end(); isStart = true }
            let word = token.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            if word.count > 1, word.first?.isUppercase == true, !words(word).contains(where: { said.contains($0) || Self.datesAndDays.contains($0) }) {
                run.append(word)
                if !isStart { inside += 1 }
            } else {
                end()
            }
            guard let last = token.last(where: { !"*_\"'”“’»)".contains($0) }) else { continue }
            isStart = ".!?:;…".contains(last)
            if !last.isLetter, !last.isNumber { end() }
        }
        end()
        return out
    }
}
