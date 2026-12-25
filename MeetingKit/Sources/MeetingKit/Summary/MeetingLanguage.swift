import Foundation

/// The languages a summary has headings for. A summary in another language gets English ones.
enum MeetingLanguage: String, CaseIterable, Sendable {
    case en, de, nl, es, fr, it, pt

    /// How the language is named to the model.
    var name: String {
        switch self {
        case .en: "English"
        case .de: "German"
        case .nl: "Dutch"
        case .es: "Spanish"
        case .fr: "French"
        case .it: "Italian"
        case .pt: "Portuguese"
        }
    }

    struct Headings: Sendable { var decisions, actions, questions, alsoNoted, by: String }

    var headings: Headings {
        switch self {
        case .en: Headings(decisions: "Decisions", actions: "Action items", questions: "Open questions", alsoNoted: "Also noted", by: "by")
        case .de: Headings(decisions: "Entscheidungen", actions: "Aufgaben", questions: "Offene Fragen", alsoNoted: "Außerdem notiert", by: "bis")
        case .nl: Headings(decisions: "Besluiten", actions: "Actiepunten", questions: "Open vragen", alsoNoted: "Ook genoteerd", by: "uiterlijk")
        case .es: Headings(decisions: "Decisiones", actions: "Tareas", questions: "Preguntas abiertas", alsoNoted: "También anotado", by: "para")
        case .fr: Headings(decisions: "Décisions", actions: "Actions", questions: "Questions ouvertes", alsoNoted: "Également noté", by: "pour")
        case .it: Headings(decisions: "Decisioni", actions: "Azioni", questions: "Domande aperte", alsoNoted: "Annotato anche", by: "entro")
        case .pt: Headings(decisions: "Decisões", actions: "Tarefas", questions: "Perguntas em aberto", alsoNoted: "Também anotado", by: "até")
        }
    }

    /// Small words that carry a language and that its neighbours do not share, or share least.
    private var commonWords: Set<String> {
        switch self {
        case .en: ["the", "and", "is", "that", "it", "you", "of", "to", "what", "for", "not", "are", "this", "with", "have", "they", "but", "yes"]
        case .de: ["der", "die", "das", "und", "ist", "nicht", "ich", "wir", "zu", "auf", "mit", "auch", "aber", "noch", "ein", "haben", "ja", "sie"]
        case .nl: ["het", "een", "en", "niet", "ik", "je", "van", "dat", "maar", "ook", "voor", "nog", "wel", "hebben", "zijn", "op", "ja", "we"]
        case .es: ["el", "la", "que", "y", "en", "los", "no", "con", "para", "una", "pero", "esta", "lo", "por", "se", "muy", "si", "es"]
        case .fr: ["le", "la", "et", "les", "des", "est", "pas", "je", "nous", "vous", "pour", "dans", "sur", "mais", "avec", "ce", "oui", "une"]
        case .it: ["il", "di", "che", "non", "per", "una", "sono", "con", "anche", "ma", "questo", "della", "si", "abbiamo", "ho", "lo", "la", "e"]
        case .pt: ["o", "que", "nao", "para", "uma", "com", "voce", "mas", "isso", "em", "esta", "nos", "os", "um", "do", "da", "sim", "e"]
        }
    }

    /// The language most of the text is in; nil when that is not clear, also when it is mixed.
    static func detect(_ texts: some Sequence<String>) -> MeetingLanguage? {
        var counts: [String: Int] = [:], total = 0
        for text in texts {
            for word in words(text) { counts[word, default: 0] += 1; total += 1 }
            if total > 20_000 { break }
        }
        let scores = allCases.map { l in (l, l.commonWords.reduce(0) { $0 + (counts[$1] ?? 0) }) }.sorted { $0.1 > $1.1 }
        let (best, hits) = scores[0]
        guard hits * 20 >= total, hits >= 3, Double(hits) > 1.25 * Double(scores[1].1) else { return nil }
        return best
    }

    /// Takes "de", "German" or "Deutsch". Nil for a language without headings here.
    static func named(_ text: String) -> MeetingLanguage? {
        let own: [MeetingLanguage: String] = [.de: "deutsch", .nl: "nederlands", .es: "espanol", .fr: "francais", .it: "italiano", .pt: "portugues"]
        let wanted = fold(text)
        return allCases.first { $0.rawValue == wanted || fold($0.name) == wanted || own[$0] == wanted }
    }
}

/// Without case and accents, the way names and headings are compared.
func fold(_ s: String) -> String {
    s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// The words of a text, folded, without punctuation.
func words(_ s: String) -> [String] {
    fold(s).split { !$0.isLetter && !$0.isNumber }.map(String.init)
}
