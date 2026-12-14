import Foundation

/// TC#344, gap 3: an acceptance of work that changes a deploy or a host's state checks the observed live end
/// state, never only the worker's words. Such work is named by its acceptance criteria (deploy, live, domain,
/// production, an address, a host state); its `accepted` needs an evidence line `Live: …` reporting an executed,
/// passing read-only check (e.g. `Live: curl -s https://example.org | grep 'href=…' → vorhanden`), judged like a
/// visible check (`BoardVisibleCheck`): open, pending or failed checks do not count. Work whose criteria only
/// mention such a state without changing one (a pure code change delivered later through the release channel)
/// is waived explicitly by a line `Kein Live-Zustand: <Grund>`, never silently.
public enum LiveEndState {
    public static let prefixes = ["live:", "live-prüfung:", "live-endzustand:"]
    public static let waiverPrefix = "kein live-zustand:"
    /// The criterion a board start adds when its briefing names a deploy or host state.
    public static let criterion = "Live-Endzustand nach dem Deploy bzw. am Host beobachtet und als evidence "
        + "„Live: …“ belegt (lesende Prüfung je Domain/Host, z. B. curl oder Playwright); Worker-Text allein "
        + "schließt nicht ab."
    public static let refusal = "accepted braucht hier einen Live-Endzustand: Die Abnahmekriterien betreffen "
        + "einen Deploy oder Host-Zustand, aber keine evidence-Zeile beginnt mit „Live:“ und meldet eine "
        + "ausgeführte, bestandene lesende Prüfung (z. B. „Live: curl -s https://… → href vorhanden“). "
        + "Nichts verbucht; Live-Prüfung ausführen und mit neuer request_id erneut entscheiden (ändert die "
        + "Arbeit keinen Live-Zustand: Zeile „Kein Live-Zustand: <Grund>“)."

    private static let pattern = #"(?<![\p{L}\p{N}])(?:deploy\w*|ausgerollt|ausrollen|live|liveschaltung|"#
        + #"produktion\w*|production|domains?|host-?zustand|https?://)"#
    private static let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])

    /// Whether any of the texts names a deploy or a host's live state.
    public static func isRequired(by texts: [String]) -> Bool {
        guard let regex else { return false }
        return texts.contains { text in
            regex.firstMatch(in: text, range: NSRange(text.startIndex ..< text.endIndex, in: text)) != nil
        }
    }

    /// An evidence line reporting an executed, passing live check.
    public static func isObserved(_ line: String) -> Bool {
        BoardVisibleCheck.isExecuted(line, prefixes: prefixes)
    }

    /// An explicit statement that the work changes no live state, with its reason.
    public static func isWaived(_ line: String) -> Bool {
        let lower = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.hasPrefix(waiverPrefix) else { return false }
        return lower.dropFirst(waiverPrefix.count).filter(\.isLetter).count >= 8
    }

    private static let closing: [Character: Set<Character>] = [
        "\"": ["\""], "'": ["'"], "`": ["`"], "„": ["“", "”"], "“": ["”"], "‚": ["‘", "’"], "‘": ["’"],
    ]

    /// A live line the Cockpit can execute itself (TC#344 point 3): `Live: https://… enthält <Text>`.
    public struct Assertion: Equatable, Sendable {
        public let url: URL
        public let text: String
    }

    /// The executable form of `line`, or nil for free text (which keeps the old judgement). Only https; the
    /// expected text loses enclosing quotes and must not be empty.
    public static func assertion(_ line: String) -> Assertion? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let prefix = prefixes.first(where: { trimmed.lowercased().hasPrefix($0) }) else { return nil }
        let body = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        guard let match = body.range(of: #"^https://\S+\s+enthält\s+"#, options: .regularExpression) else { return nil }
        let head = body[match].split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        var text = body[match.upperBound...].trimmingCharacters(in: .whitespaces)
        if text.count > 1, let first = text.first, let last = text.last, closing[first]?.contains(last) == true {
            text = String(text.dropFirst().dropLast()) // Only the outer pair: quotes inside the text belong to it.
        }
        guard let url = URL(string: head), url.scheme == "https", url.host?.isEmpty == false, !text.isEmpty,
              text.count <= 500 else { return nil }
        return Assertion(url: url, text: text)
    }

    /// Nil when the decision may stand; else the refusal. Only `accepted` of live work needs the line.
    public static func refusal(accepting: Bool, criteria: [String], evidence: [String]) -> String? {
        guard accepting, isRequired(by: criteria),
              !evidence.contains(where: { isObserved($0) || isWaived($0) }) else { return nil }
        return refusal
    }
}
