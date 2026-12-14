import Foundation

/// Whether a message or goal of the coordinator may go to a session (ADR 0027). The asking session
/// and the sessions linked to it may always be addressed. Any other one only when the user's own
/// words name it: its project, title, label or tile ID. A session's own request without the user
/// reaches no other session. What fails goes back to the user as a question, nothing is sent; a
/// reply that affirms it lets exactly that target through once (`OrchestratorRoutingRefusals`).
public enum OrchestratorRouting {
    public struct Target: Sendable {
        /// Project, title, label, role and tile IDs of the session.
        public let names: [String]
        /// The asking session, its worker or the session it works for.
        public let isOriginOrLinked: Bool
        /// Registered project names may accept an unambiguous branding suffix; tile labels and IDs stay exact.
        public let projectNames: [String]
        /// The names of every other session: words that fit one of them as well name neither.
        public let otherSessions: [[String]]
        /// Project names among `otherSessions`, in the same groups and order.
        public let otherProjectNames: [[String]]

        public init(
            names: [String], isOriginOrLinked: Bool, projectNames: [String] = [], otherSessions: [[String]] = [],
            otherProjectNames: [[String]] = [],
        ) {
            self.names = names
            self.isOriginOrLinked = isOriginOrLinked
            self.projectNames = projectNames
            self.otherSessions = otherSessions
            self.otherProjectNames = otherProjectNames
        }
    }

    /// Words of the Cockpit itself; a tile of that name is not named by the user asking about them.
    static let cockpitTerms: Set = ["jev", "cockpit", "terminal cockpit", "orchestrator", "orchestrierung"]
    /// Default titles every new tile carries; "starte eine neue Session in X" names none of them.
    static let genericNames: Set = ["neue session", "new session", "session"]

    /// `request` is what the user said (their last direct chat messages or the "@o" text); nil for a
    /// request no user typed.
    public static func allows(_ target: Target, request: String?) -> Bool {
        if target.isOriginOrLinked {
            return true
        }
        guard let request, !request.isEmpty else { return false }
        return target.names.contains {
            let name = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return eligibleName(name) && mentions(name, in: request)
        }
            || namedByWords(target, in: request) || designatesProject(target, in: request)
    }

    /// "Projekt: Terminal Cockpit.", "im Projekt „Terminal Cockpit“": the user names the project as such.
    /// That names even a project whose name is a Cockpit term, which a mere mention never does (two
    /// operator tasks for "Projekt: Terminal Cockpit" were refused on 03.11.2026). The name must end
    /// the phrase, so "Projekt: Terminal Cockpit-iOS" names no "Terminal Cockpit", and a negated
    /// designation ("nicht im Projekt …") names nothing.
    static func designatesProject(_ target: Target, in request: String) -> Bool {
        let text = folded(request)
        return target.projectNames.contains { name in
            let name = folded(name)
            guard name.count >= 3, !genericNames.contains(name) else { return false }
            let pattern = #"\b(projekt|project)\s*:?\s*["'„“”»«]?"# + NSRegularExpression.escapedPattern(for: name)
                + #"(?=\s*($|[.,;!?)\]"'“”»«]))"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else {
                return false
            }
            return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).contains { match in
                guard let range = Range(match.range, in: text) else { return false }
                return text[..<range.lowerBound].range(
                    of: #"\b(nicht|not|kein\w*|no|statt|anstatt|instead)\s+(\w+\s+){0,2}$"#,
                    options: .regularExpression,
                ) == nil
            }
        }
    }

    private static func folded(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
    }

    /// The user shortens and reorders a long name: "cockpit iOS app" for "Terminal Cockpit ·
    /// iOS-App-Überarbeitung" was refused on 30.09.2026. Most of one name's own words, in any order
    /// and case, within one line of the user's words name it, unless they name another session as
    /// well: shared everyday words ("iOS", "App") then name neither, and the user is asked.
    static func namedByWords(_ target: Target, in request: String) -> Bool {
        request.split(whereSeparator: \.isNewline).contains { line in
            let line = String(line)
            let words = Set(significantWords(line))
            return target.names.contains { name in
                let isProject = target.projectNames.contains { sameName($0, name) }
                return namesByWords(name, words: words, allowsBrandingSuffix: isProject)
            }
                && !target.otherSessions.enumerated().contains { index, names in
                    let projects = target.otherProjectNames.indices.contains(index) ? target
                        .otherProjectNames[index] : []
                    return names.contains {
                        let name = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        return eligibleName(name) && (mentions(name, in: line)
                            || namesByWords(
                                name,
                                words: words,
                                allowsBrandingSuffix: projects.contains { sameName($0, name) },
                            ))
                    }
                }
        }
    }

    /// At least two of the name's words and more than half of them. A title cut off with "…" is the
    /// start of a prompt, no name the user gives: its words are the user's own everyday words.
    static func namesByWords(_ name: String, words: Set<String>, allowsBrandingSuffix: Bool = false) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.hasSuffix("…") else { return false }
        let own = Set(significantWords(name))
        // Registered project folders sometimes omit the final branding letter (WingTsu/WingTsun).
        // Admit that one-letter variant only for a long, otherwise unambiguous project word.
        if allowsBrandingSuffix, own.count == 1, let word = own.first,
           word.count >= 6, word.allSatisfy(\.isLetter),
           words.contains(where: { $0.count == word.count + 1 && $0.hasPrefix(word) && $0.last?.isLetter == true }) {
            return true
        }
        if allowsBrandingSuffix, namesProjectByDistinctiveWord(own, words: words) {
            return true
        }
        let shared = own.intersection(words).count
        return own.count >= 2 && shared >= 2 && shared * 2 > own.count
    }

    /// A registered project is also named by one long word of its own ("Dashboard Seite" for
    /// dashboard.example.invalid) or by a clear prefix of its single-word name ("ps5mod Manager" for
    /// PS5ModBridge); both were refused on 13.10.2026. Another project fitting the same word
    /// still makes the request name neither (`namedByWords`).
    static func namesProjectByDistinctiveWord(_ own: Set<String>, words: Set<String>) -> Bool {
        if own.contains(where: { $0.count >= 6 && words.contains($0) }) {
            return true
        }
        // Its genitive or plural names it too ("Embexas Widget"; an "@o" from the Rosenhof session was
        // refused as naming no project, 26.10.2026); a compound ("Kundendaten") does not.
        if own.contains(where: { word in
            word.count >= 6 && word
                .allSatisfy(\.isLetter) && (words.contains(word + "s") || words.contains(word + "es"))
        }) {
            return true
        }
        guard own.count == 1, let word = own.first else { return false }
        return words.contains { $0.count >= 5 && $0.count * 2 >= word.count && $0 != word && word.hasPrefix($0) }
    }

    static func eligibleName(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = name.lowercased()
        return name.count >= 3 && !cockpitTerms.contains(key) && !genericNames.contains(key)
    }

    static func sameName(_ lhs: String, _ rhs: String) -> Bool {
        lhs.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(
            rhs.trimmingCharacters(in: .whitespacesAndNewlines),
        ) == .orderedSame
    }

    static func significantWords(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { $0.count >= 3 && !unnamingWords.contains($0) && !fillerWords.contains($0) }
    }

    /// Words that name no particular session, folded: the Cockpit's own, default titles, providers
    /// and models (labels read "Location Guru · Claude · Opus 5.5").
    static let unnamingWords: Set = [
        "jev", "cockpit", "terminal", "orchestrator", "orchestrierung", "neue", "new", "session", "sitzung",
        "claude", "codex", "opus", "sonnet", "haiku", "gpt", "deepseek", "worker", "agent", "agenten",
    ]

    /// German and English function words and everyday verbs, folded. Prompt-like titles consist of
    /// them ("Ich finde die Idee ganz cool, daraus auch eine iOS-App …"); two of them in any request
    /// named such a tile (review of 30.09.2026).
    static let fillerWords: Set = [
        "aber", "alle", "alles", "als", "also", "auch", "auf", "aus", "bei", "beim", "bin", "bis", "bitte",
        "dann", "das", "dass", "dem", "den", "denn", "der", "des", "die", "dies", "diese", "diesem", "diesen",
        "dieser", "dieses", "dich", "dir", "doch", "dort", "durch", "ein", "eine", "einem", "einen", "einer",
        "eines", "etwas", "euch", "fur", "ganz", "gegen", "gerade", "gern", "gerne", "geht", "gibt", "gut",
        "hab", "habe", "haben", "hast", "hat", "hatte", "hier", "ich", "ihm", "ihn", "ihr", "ihre", "immer",
        "ist", "jetzt", "kann", "kannst", "kein", "keine", "konnte", "mach", "mache", "machen", "mal", "man",
        "mehr", "mich", "mir", "mit", "muss", "nach", "nein", "nicht", "noch", "nun", "nur", "oder", "ohne",
        "sag", "sage", "sagen", "schau", "schon", "sehr", "sein", "seine", "sich", "sie", "sind", "soll",
        "sollst", "steht", "uber", "und", "uns", "unser", "unter", "vom", "von", "vor", "war", "was", "weil",
        "wenn", "wer", "wie", "wir", "wird", "wurde", "zum", "zur", "finde", "frage", "fragen", "prufe",
        "prufen", "schick", "the", "and", "for", "you", "your", "can", "could", "would", "should", "what",
        "this", "that", "with", "from", "have", "has", "not", "but", "are", "all", "just", "please",
        "now", "then", "into", "about", "here", "there", "some", "any", "our", "out", "get", "let", "make",
    ]

    /// Whether the user's words ask for a new session: "starte eine neue Session in B", "leg eine
    /// eigene Session an". The coordinator then wrote into B's running session instead (05.10.2026).
    public static func asksForNewSession(_ request: String?) -> Bool {
        guard let request else { return false }
        let text = request.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
        let adjective = #"(neue[nmrs]?|eigene[nmrs]?|separate[nmrs]?|frische[nmrs]?|new|separate|fresh)"#
        let pattern = #"\b"# + adjective + #"\s+(session|sitzung|kachel)"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    /// Whether a reply agrees: it starts with a yes ("ja", "ok", "genau" …) and says no "nein" or "nicht".
    public static func affirms(_ reply: String) -> Bool {
        let words = reply.lowercased().split { !$0.isLetter }.map(String.init)
        guard let first = words.first else { return false }
        let yes: Set = [
            "ja", "jo", "jep", "jawohl", "ok", "okay", "genau", "richtig", "passt", "klar", "sicher", "gern",
            "gerne", "bitte", "korrekt", "stimmt", "yes", "yep", "sure",
        ]
        let no: Set = ["nein", "nicht", "nee", "no", "not", "falsch", "stopp", "stop", "abbrechen"]
        return yes.contains(first) && !words.contains(where: no.contains)
    }

    /// `name` stands in `text` as a whole: no letter or digit right before or after it.
    public static func mentions(_ name: String, in text: String) -> Bool {
        var searchStart = text.startIndex
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        while let range = text.range(of: name, options: options, range: searchStart ..< text.endIndex) {
            let before = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
            let after = range.upperBound < text.endIndex ? text[range.upperBound] : nil
            // "EmbexaChat": a capital right after a lower-case end starts a new word of a camel-case name.
            let last = text[text.index(before: range.upperBound)]
            let camelCase = after.map { $0.isUppercase && last.isLowercase } ?? false
            if !isWordCharacter(before), !isWordCharacter(after) || camelCase {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private static func isWordCharacter(_ character: Character?) -> Bool {
        guard let character else { return false }
        return character.isLetter || character.isNumber
    }
}

/// Targets the routing check refused, each until the user's next reply: a reply that affirms the
/// question lets exactly that target through once; any other reply ends it. Keys name the target
/// ("session:<id>", "project:<id>", "jev").
public struct OrchestratorRoutingRefusals: Sendable {
    /// An answer after this long no longer confirms the question.
    public static let lifetime: TimeInterval = 15 * 60
    private var refused: [String: Date] = [:]

    public init() {}

    public mutating func refuse(_ key: String, at date: Date = Date()) {
        refused[key] = date
    }

    /// True once when the user's first reply after the refusal (`replies` oldest first) affirms it.
    public mutating func takeConfirmation(
        for key: String, replies: [(date: Date, text: String)], now: Date = Date(),
    ) -> Bool {
        guard let at = refused[key] else { return false }
        guard now.timeIntervalSince(at) <= Self.lifetime else {
            refused[key] = nil
            return false
        }
        guard let reply = replies.first(where: { $0.date > at }) else { return false }
        refused[key] = nil
        return OrchestratorRouting.affirms(reply.text)
    }
}
