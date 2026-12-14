import ClaudeCLIAdapter
import CompanionAPI
import CoreDomain
import Foundation

/// Answers read from a question that lists no options: a lead in `dontAsk` mode has no AskUserQuestion
/// and asks in prose (ADR 0037), so its "Wartet auf dich" came without anything to click (TC#147,
/// 22.11.2026). Jev only classifies (`DecisionCatalog.questionKind`); the words come from the text: the
/// alternatives it names ("… oder …?"), a bulleted list after the ask, otherwise yes and no for a
/// yes/no question. The recommended answer goes first; free text always stays.
enum QuestionDerivedChoices {
    static func options(in text: String, kind: DecisionCatalog.QuestionKind? = nil) -> [String] {
        guard ![.open, .credentials].contains(kind), let ask = lastAsk(in: text) else { return [] }
        let named = alternatives(in: ask.question)
        // A question that names alternatives is never answered yes or no, even where they cannot be read.
        let found = bulleted(in: ask.tail).nonEmpty ?? named
            ?? (kind == .yesNo || isYesNo(ask.question) ? yesNo(ask.question) : [])
        return recommendedFirst(found, in: text)
    }

    /// The last question of the last two paragraphs, outside code and quotes, with the lines after it;
    /// else the reply convention's "❓ Entscheidung:" line.
    private static func lastAsk(in text: String) -> (question: String, tail: String)? {
        let prose = text.replacingOccurrences(of: #"(?s)```.*?```"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"`[^`\n]*`"#, with: "", options: .regularExpression)
        let tail = prose.components(separatedBy: "\n\n").suffix(2).joined(separator: "\n")
            .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix(">") }
            .joined(separator: "\n")
        let pattern = #"[^.!?:\n]+\?(?=[\s*)]|$)"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.matches(in: tail, range: NSRange(tail.startIndex..., in: tail)).last,
           let range = Range(match.range, in: tail) {
            return (plain(String(tail[range])), String(tail[range.upperBound...]))
        }
        // An offer without a question mark: "Willst du es im Video sehen, gib den Treiber frei. Sonst …"
        // (AhoiBrowser, build 1994: the card had nothing to click).
        let offer = #"(?im)(?:^|(?<=[.!]\s))(?:willst|möchtest|magst|soll|sollen|darf|kannst)\s+"#
            + #"(?:du|ich|wir)\b[^.!?\n]*"#
        if let regex = try? NSRegularExpression(pattern: offer),
           let match = regex.matches(in: tail, range: NSRange(tail.startIndex..., in: tail)).last,
           let range = Range(match.range, in: tail) {
            return (plain(String(tail[range])), String(tail[range.upperBound...]))
        }
        guard let found = ReplyMarker.find(in: text), found.marker == .decision, !found.isInferred else { return nil }
        let after = text.range(of: found.text).map { String(text[$0.upperBound...]) } ?? ""
        return (plain(found.text), after)
    }

    /// Two to four bullets right after the ask ("- …", "• …", "* …"), each as written.
    private static func bulleted(in tail: String) -> [String] {
        var items: [String] = []
        for line in tail.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let range = trimmed.range(of: #"^[-•*]\s+"#, options: .regularExpression) else {
                if items.isEmpty, trimmed.isEmpty {
                    continue
                }
                break
            }
            items.append(QuestionTextChoices.fullLabel(String(trimmed[range.upperBound...])))
        }
        return (2 ... 4).contains(items.count) && items.allSatisfy { !$0.isEmpty } ? items : []
    }

    /// "Soll ich A oder B?", "A, B oder C?", "Should I A or B?": the alternatives without the lead-in.
    /// Nil where the question names none ("…, oder?", "… oder nicht?"); empty where it names some that
    /// cannot be read as answers (a part that opens a clause of its own).
    private static func alternatives(in question: String) -> [String]? {
        let body = question.trimmingCharacters(in: CharacterSet(charactersIn: "? ").union(.whitespacesAndNewlines))
        let parts = body.components(separatedBy: #"\s+(?:oder|or|bzw\.)\s+"#, regex: true).map(trimmed)
        guard parts.count > 1, !(parts.count == 2 && isTag(parts[1])) else { return nil }
        // Before the first alternative: words ahead of the lead-in ("Alles klar, sollen wir …"), a bare
        // lead-in ("Möchtest du,") or a clause ("Wenn …,", "…, bis CI grün ist,") is no option; the
        // words after a colon are.
        let pieces = parts[0].split(separator: ",").map(String.init)
        let lastLeadIn = pieces.lastIndex { hasLeadIn($0) } ?? 0
        let head = pieces[lastLeadIn...].map { trimmed(strippingLeadIn($0)) }
            .filter { !$0.isEmpty && !opensClause($0, inserted: true) }
        guard !head.isEmpty else { return [] }
        let options = (head + parts.dropFirst().map { trimmed(strippingLeadIn($0)) })
        guard (2 ... 4).contains(options.count),
              options.allSatisfy({ !$0.isEmpty && !opensClause($0) && $0.split(separator: " ").count <= 20 })
        else { return [] }
        return options.map(capitalized)
    }

    private static func hasLeadIn(_ text: String) -> Bool {
        let piece = text.trimmingCharacters(in: .whitespaces)
        return piece.contains(":") || piece.range(of: leadIn, options: .regularExpression) != nil
    }

    /// A clause of its own. Inserted between commas, "bis"/"until" opens one too ("…, bis CI grün ist,");
    /// as an alternative it is a time ("oder bis morgen warten").
    private static func opensClause(_ text: String, inserted: Bool = false) -> Bool {
        let opener = #"(?i)^(?:wenn|falls|da|weil|nachdem|sobald|bevor|damit|sodass|obwohl|ob|dass|"#
            + #"welche[rsnm]?|wie|was|wo|wann|warum|wer|if|when|since|because|which|what|how|where|whether|"#
            + #"that|after|before|unless|although|so that|as discussed|as agreed"#
            + (inserted ? #"|bis|until)\b"# : #")\b"#)
        return text.range(of: opener, options: .regularExpression) != nil
    }

    /// Without the commas and stops around it; brackets stay ("Variante A (empfohlen)").
    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: #",;.:!?"'„“”"#)))
    }

    private static let leadIn = #"(?i)^(?:(?:dass|that)\s+(?:ich|wir|i|we)\b\s*|(?:(?:und|also|dann|jetzt|nun|so)\s+)?"#
        + #"(?:soll(?:en|st)?|möchtest|willst|wollen|würdest|darf|dürfen|kann|können|nehme|nehmen|"#
        + #"bevorzugst|machen|mache|should|shall|do you want|would you like|want|can|may)\s+"#
        + #"(?:(?:ich|wir|du|es|me to|i|we|you)\b)?\s*(?:(?:to|lieber|eher|zuerst|erst)\b)?\s*)"#

    private static func strippingLeadIn(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if let colon = trimmed.lastIndex(of: ":") {
            return String(trimmed[trimmed.index(after: colon)...])
        }
        guard let range = trimmed.range(of: leadIn, options: .regularExpression) else { return trimmed }
        return String(trimmed[range.upperBound...])
    }

    private static func isTag(_ text: String) -> Bool {
        ["", "nicht", "not", "wie", "was"].contains(text.lowercased())
    }

    /// A question that starts with its verb ("Soll ich …?", "Passt das?") or ends on a tag ("…, oder?").
    private static func isYesNo(_ question: String) -> Bool {
        let verbFirst = #"(?i)^\s*(?:und\s+|also\s+)?(?:soll|sollen|darf|dürfen|kann|kannst|können|möchtest|"#
            + #"magst|willst|"#
            + #"wollen|passt|ist|sind|bist|hast|habe|machst|mache|machen|reihe|starte|gehst|gibst|brauchst|"#
            + #"einverstanden|okay|ok|should|shall|can|may|do|does|is|are|would|will|ready)\b"#
        let tag = #"(?i),\s*(?:oder|ok|okay|einverstanden|right)\s*\?\s*$"#
        return question.range(of: verbFirst, options: .regularExpression) != nil
            || question.range(of: tag, options: .regularExpression) != nil
    }

    private static func yesNo(_ question: String) -> [String] {
        let english = question.range(
            of: #"(?i)^\s*(?:should|shall|can|may|do|does|is|are|would|will|ready)\b"#, options: .regularExpression,
        ) != nil
        return english ? ["Yes", "No"] : ["Ja", "Nein"]
    }

    /// "(empfohlen)", "(recommended)" on an option, or the option named after "Empfehlung:"/"Ich empfehle".
    private static func recommendedFirst(_ options: [String], in text: String) -> [String] {
        let mark = #"(?i)\((?:empfohlen|recommended)\)"#
        let marked = options.firstIndex { $0.range(of: mark, options: .regularExpression) != nil }
        let cue = #"(?i)(?:empfehlung|empfehle|recommend(?:ation)?)\W+[^\n]+"#
        let advice = text.range(of: cue, options: .regularExpression).map { text[$0].lowercased() }
        let named = advice.flatMap { advice in
            options.firstIndex { advice.contains($0.lowercased()) && $0.count > 2 }
        }
        guard let index = marked ?? named, index > 0 else { return options }
        var ordered = options
        ordered.insert(ordered.remove(at: index), at: 0)
        return ordered
    }

    private static func plain(_ text: String) -> String {
        NotificationPlainText.from(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func capitalized(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }
}

extension QuestionDerivedChoices {
    private static let recommendedTag = #"(?i)\s*(?:\((?:empfohlen|recommended)\)|\[(?:empfohlen|recommended)\]"#
        + #"|(?:[–—-]\s*|:\s*)(?:empfohlen|recommended)\b)"#
    private static let binaryYesRegexes = binaryRegexes(
        "if-yes", #"folgen?\s+bei\s+ja|bei\s+ja|wenn\s+ja|if\s+yes|on\s+yes"#,
    )
    private static let binaryNoRegexes = binaryRegexes(
        "if-no", #"folgen?\s+bei\s+nein|bei\s+nein|wenn\s+nein|if\s+no|on\s+no"#,
    )
    private static let recommendationRegexes: [NSRegularExpression] = [
        #"(?im)(?:^|\b)\*{0,2}(?:empfehlung|recommendation)\*{0,2}\s*[:–—-]\s*\*{0,2}\s*([^\n]+)"#,
        #"(?im)\b(?:ich empfehle|wir empfehlen|i recommend|we recommend)\s+([^\n.!?]+)"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static func binaryRegexes(_ flag: String, _ cue: String) -> [NSRegularExpression] {
        [
            #"(?im)--\#(flag)(?:=|\s+)([^\n]+?)(?=\s+--[a-z0-9-]+\b|$)"#,
            #"(?im)^\s*(?:[-•*]\s*)?\*{0,2}(?:\#(cue))\*{0,2}\s*(?::|→|->|[–—-])\s*\*{0,2}\s*(.+)$"#,
            #"(?i)\b(?:\#(cue))\*{0,2}\s*:\s*\*{0,2}\s*([^.\n]+)"#,
        ].compactMap { try? NSRegularExpression(pattern: $0) }
    }

    static func strippingRecommendedTag(_ text: String) -> String {
        text.replacingOccurrences(of: recommendedTag, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func binaryConsequences(in text: String) -> QuestionCardFields.BinaryConsequences? {
        let prose = unquotedProse(text)
        let ifYes = firstCapture(in: prose, regexes: binaryYesRegexes)
        let ifNo = firstCapture(in: prose, regexes: binaryNoRegexes)
        return ifYes != nil || ifNo != nil ? .init(ifYes: ifYes, ifNo: ifNo) : nil
    }

    static func optionImpact(
        from seed: CockpitQuestion.OptionSeed, binary: QuestionCardFields.BinaryConsequences?,
    ) -> QuestionCardFields.OptionImpact {
        let tagged = seed.label.range(of: recommendedTag, options: .regularExpression) != nil
            || (seed.detail?.range(of: recommendedTag, options: .regularExpression) != nil)
        let cleanLabel = strippingRecommendedTag(seed.label)
        let explicit = seed.detail.map { strippingRecommendedTag($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let split = explicit == nil ? splitInlineConsequence(cleanLabel) : (title: cleanLabel, consequence: explicit)
        let fallback = yesNoPolarity(split.title).flatMap { $0 ? binary?.ifYes : binary?.ifNo }
        return .init(
            key: seed.key, label: split.title, consequence: split.consequence ?? fallback, isRecommended: tagged,
        )
    }

    static func resolveRecommendation(in text: String, impacts: inout [QuestionCardFields.OptionImpact]) -> String? {
        if let marked = impacts.first(where: \.isRecommended) {
            return marked.label
        }
        guard let advice = firstCapture(in: unquotedProse(text), regexes: recommendationRegexes) else { return nil }
        let order = impacts.indices.sorted { impacts[$0].label.count > impacts[$1].label.count }
        if let index = order.first(where: { idx in
            let label = impacts[idx].label
            let pat = #"(?i)(?<![\p{L}\p{N}])\#(NSRegularExpression.escapedPattern(for: label))(?![\p{L}\p{N}])"#
            return label.count >= 2 && advice.range(of: pat, options: .regularExpression) != nil
        }) {
            let hit = impacts[index]
            impacts[index] = .init(key: hit.key, label: hit.label, consequence: hit.consequence, isRecommended: true)
            return hit.label
        }
        return advice
    }

    static func yesNoPolarity(_ label: String) -> Bool? {
        switch label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ja", "yes", "freigeben", "erlauben", "bestätigen", "approve": true
        case "nein", "no", "ablehnen", "abbrechen", "decline", "reject": false
        default: nil
        }
    }

    private static func splitInlineConsequence(_ label: String) -> (title: String, consequence: String?) {
        for sep in [" – ", " — ", " → ", " -> ", " - ", ": "] {
            guard let range = label.range(of: sep) else { continue }
            let left = label[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let right = label[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            let valid = sep == ": "
                ? ((2 ... 45).contains(left.count) && right.count >= 4)
                : (!left.isEmpty && !right.isEmpty)
            if valid {
                return (left, right)
            }
        }
        return (label, nil)
    }

    private static func unquotedProse(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?s)```.*?```"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"`[^`\n]*`"#, with: "", options: .regularExpression)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix(">") }.joined(separator: "\n")
    }

    private static func firstCapture(in text: String, regexes: [NSRegularExpression]) -> String? {
        for regex in regexes {
            guard let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
                  match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { continue }
            let cleaned = plain(String(text[range]))
                .trimmingCharacters(in: CharacterSet(charactersIn: #""'„“”*"#).union(.whitespacesAndNewlines))
            if !cleaned.isEmpty {
                return cleaned
            }
        }
        return nil
    }
}

private extension String {
    func components(separatedBy pattern: String, regex _: Bool) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return [self]
        }
        var parts: [String] = []
        var start = startIndex
        for match in expression.matches(in: self, range: NSRange(startIndex..., in: self)) {
            guard let range = Range(match.range, in: self) else { continue }
            parts.append(String(self[start ..< range.lowerBound]))
            start = range.upperBound
        }
        parts.append(String(self[start...]))
        return parts
    }
}

private extension Array {
    var nonEmpty: Self? {
        isEmpty ? nil : self
    }
}
