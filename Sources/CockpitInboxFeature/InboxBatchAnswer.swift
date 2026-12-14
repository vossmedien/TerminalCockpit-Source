import CryptoKit
import Foundation

/// One line's outcome in a batch answer (`Q33 ja, Q35 A, Q39 2`; TC#233): queued via its own
/// `InboxActionRequest` or rejected with a concrete reason without stopping other lines.
public struct InboxBatchAnswerItem: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case queued, rejected }

    public let line: String; public let status: Status
    public let shortID, answer, requestID, eventID, detail: String?
    public let phase: InboxActionReceipt.Phase?

    private enum CodingKeys: String, CodingKey {
        case line, shortID = "short_id", answer, status, phase, requestID = "request_id", eventID = "event_id", detail
    }

    public init(
        line: String, shortID: String?, answer: String? = nil, status: Status, requestID: String? = nil,
        eventID: String? = nil, detail: String?, phase: InboxActionReceipt.Phase? = nil,
    ) {
        (self.line, self.shortID, self.answer, self.status) = (line, shortID, answer, status)
        (self.requestID, self.eventID, self.detail, self.phase) = (requestID, eventID, detail, phase)
    }

    public static func queued(line: String, receipt: InboxActionReceipt) -> Self {
        let req = receipt.request
        return .init(
            line: line, shortID: req.shortID, answer: req.text, status: .queued,
            requestID: req.id, eventID: req.eventID, detail: receipt.detail, phase: receipt.phase,
        )
    }
}

/// Per-line receipts for a batch answer submission (UI and `cockpit_inbox_action answers`).
public struct InboxBatchAnswerResult: Codable, Equatable, Sendable {
    public let items: [InboxBatchAnswerItem]; public let acceptedCount, rejectedCount: Int
    private enum CodingKeys: String, CodingKey {
        case items, acceptedCount = "accepted_count", rejectedCount = "rejected_count"
    }

    public init(items: [InboxBatchAnswerItem]) {
        (self.items, acceptedCount, rejectedCount) = (
            items, items.count(where: { $0.status == .queued }), items.count(where: { $0.status == .rejected }),
        )
    }
}

/// Parses a batch answer line (`Q33 ja, Q35 A, Q39 2`) and resolves options without guessing (TC#233).
public enum InboxBatchAnswer {
    public struct ParsedLine: Equatable,
        Sendable { public let raw, answer: String; public let shortID, parseError: String? }
    public struct Target: Equatable, Sendable {
        public let shortID, eventID: String; public let eventRevision: Int
        public let answerable: Bool; public let options: [String]?
        public init(shortID: String, eventID: String, eventRevision: Int, answerable: Bool, options: [String]?) {
            (self.shortID, self.eventID, self.eventRevision) = (shortID, eventID, eventRevision)
            (self.answerable, self.options) = (answerable, options)
        }
    }

    public enum LookupOutcome: Equatable, Sendable { case open(Target), closed, unknown, forbidden(String) }
    public enum OptionResolution: Equatable, Sendable {
        case resolved(String), empty, outOfRange(count: Int, isLetter: Bool), ambiguous([String])
    }

    public enum PlannedOutcome: Equatable, Sendable { case ready(target: Target, answer: String), rejected(String) }
    public struct PlannedLine: Equatable,
        Sendable { public let raw: String; public let shortID, answer: String?; public let outcome: PlannedOutcome }

    public static func parse(_ input: String) -> [ParsedLine] {
        splitSegments(input).map(parseSegment)
    }

    public static func plan(_ input: String, lookup: (String) -> LookupOutcome) -> [PlannedLine] {
        let parsed = parse(input)
        let counts = Dictionary(grouping: parsed.compactMap(\.shortID), by: \.self).mapValues(\.count)
        return parsed.map { planLine($0, counts: counts, lookup: lookup) }
    }

    public static func lineRequestID(batchRequestID: String, index: Int, shortID: String? = nil) -> String {
        let key = "inbox-batch:\(batchRequestID.lowercased()):\(shortID ?? String(index))"
        var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        (bytes[6], bytes[8]) = ((bytes[6] & 0x0F) | 0x50, (bytes[8] & 0x3F) | 0x80)
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        )).uuidString.lowercased()
    }

    public static func resolveOption(_ raw: String, options: [String]?) -> OptionResolution {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .empty }
        guard let options, !options.isEmpty else { return .resolved(text) }
        if let hit = resolveByPosition(text, options: options) {
            return hit
        }
        let labels = options.map { option -> (option: String, label: String) in
            let trimmed = option.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = trimmed.range(of: #"^\(?([1-9]|[A-Za-z])[\).:]\s+"#, options: .regularExpression)
                .map { String(trimmed[$0.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines) } ?? trimmed
            return (option, label)
        }
        return resolveMatch(text, labels: labels)
    }

    public static func optionRefusal(shortID: String, raw: String, resolution: OptionResolution) -> String? {
        switch resolution {
        case .resolved: nil
        case .empty: "EMPTY_ANSWER: Für \(shortID) fehlt die Antwort – z. B. „\(shortID) ja“ oder „\(shortID) 1“."
        case let .outOfRange(count, isLetter):
            "OPTION_OUT_OF_RANGE: \(shortID) hat \(count) Optionen (\(rangeLabel(count, isLetter))), nicht „\(raw)“."
        case let .ambiguous(matches):
            "OPTION_AMBIGUOUS: „\(raw)“ für \(shortID) passt auf mehrere Optionen "
                + "(\(matches.prefix(3).map { "„\($0)“" }.joined(separator: ", "))) – bitte Nummer angeben."
        }
    }

    /// Maps a short number against a published snapshot and caller rights for `InboxDecisionDesk.submitBatch`.
    public static func lookup(
        _ shortID: String, in snapshot: InboxDecisionSnapshot, next: Int?, allows: (InboxDecisionEntry) -> Bool,
    ) -> LookupOutcome {
        switch InboxShortNumbers.resolve(shortID, in: snapshot, next: next) {
        case .unknown: return .unknown
        case .closed: return .closed
        case let .open(entry):
            let label = entry.shortID ?? shortID
            guard allows(entry) else { return .forbidden("FOREIGN_TARGET: Keine Berechtigung für \(label).") }
            return .open(.init(
                shortID: label, eventID: entry.eventID, eventRevision: entry.eventRevision,
                answerable: entry.answerable, options: entry.options,
            ))
        }
    }

    /// Reconciles a batch line with an existing receipt for its deterministic per-line UUID.
    public static func retry(_ line: PlannedLine, _ existing: InboxActionReceipt, _ caller: String)
        -> InboxBatchAnswerItem {
        let req = existing.request
        let ok: Bool = switch line.outcome {
        case let .ready(target, answer):
            req.caller == caller && req.action == .answer && req.shortID == target.shortID
                && req.eventID == target.eventID && req.text == answer
        case let .rejected(reason):
            reason.hasPrefix("SHORT_ID_CLOSED:") && req.caller == caller && req.action == .answer
                && line.shortID != nil && req.shortID == line.shortID
                && closedRetryCompatible(typed: line.answer, stored: req.text)
        }
        return ok ? .queued(line: line.raw, receipt: existing) : .init(
            line: line.raw, shortID: line.shortID, status: .rejected,
            detail: InboxDecisionDeskError.conflict.localizedDescription,
        )
    }
}

private extension InboxBatchAnswer {
    static func splitSegments(_ input: String) -> [(text: String, unclosed: Bool)] {
        var result: [(String, Bool)] = [], current = "", inQuotes = false
        for ch in input {
            if !inQuotes, ch == "," || ch == ";" || ch.isNewline {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                result += trimmed.isEmpty ? [] : [(trimmed, false)]; current = ""
            } else {
                inQuotes = ch == "\"" ? !inQuotes : inQuotes; current.append(ch)
            }
        }
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? result : result + [(trimmed, inQuotes)]
    }

    static func parseSegment(_ segment: (text: String, unclosed: Bool)) -> ParsedLine {
        let raw = segment.text
        if segment.unclosed {
            let err = "PARSE_ERROR: Offenes Anführungszeichen in „\(raw)“."
            return .init(raw: raw, answer: "", shortID: nil, parseError: err)
        }
        guard let (shortID, remainder) = extractLeadingShortID(raw) else {
            let err = "PARSE_ERROR: „\(raw)“ beginnt nicht mit einer Kurznummer wie „Q33 ja“."
            return .init(raw: raw, answer: "", shortID: nil, parseError: err)
        }
        let trimmed = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        let answer = trimmed.count >= 2 && trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"")
            ? String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
        guard !answer.isEmpty else {
            let err = "EMPTY_ANSWER: Für \(shortID) fehlt die Antwort – z. B. „\(shortID) ja“ oder „\(shortID) 1“."
            return .init(raw: raw, answer: "", shortID: shortID, parseError: err)
        }
        return .init(raw: raw, answer: answer, shortID: shortID, parseError: nil)
    }

    static func extractLeadingShortID(_ raw: String) -> (String, String)? {
        let rest = raw.uppercased().hasPrefix("TC-") ? raw.dropFirst(3) : Substring(raw)
        guard rest.first == "Q" || rest.first == "q" else { return nil }
        let body = rest.dropFirst(), digits = body.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= 9, let value = Int(digits), value > 0 else { return nil }
        var after = body.dropFirst(digits.count)
        guard after.isEmpty || after.first == ":" || after.first == "=" || after.first?.isWhitespace == true
        else { return nil }
        after = after.drop(while: \.isWhitespace)
        return ("Q\(value)", String(after.first == ":" || after.first == "=" ? after.dropFirst() : after))
    }

    static func planLine(_ item: ParsedLine, counts: [String: Int], lookup: (String) -> LookupOutcome) -> PlannedLine {
        let ans = item.answer.isEmpty ? nil : item.answer
        guard item.parseError == nil, let shortID = item.shortID else {
            let err = item.parseError ?? "PARSE_ERROR: Ungültige Zeile."
            return .init(raw: item.raw, shortID: item.shortID, answer: ans, outcome: .rejected(err))
        }
        if (counts[shortID] ?? 0) > 1 {
            let msg = "DUPLICATE_SHORT_ID: \(shortID) kommt mehrfach vor – bitte eindeutig einmal angeben."
            return .init(raw: item.raw, shortID: shortID, answer: ans, outcome: .rejected(msg))
        }
        let outcome: PlannedOutcome = switch lookup(shortID) {
        case .unknown: .rejected("SHORT_ID_UNKNOWN: \(shortID) unbekannt – Nummer aus cockpit_inbox_decisions nehmen.")
        case .closed: .rejected("SHORT_ID_CLOSED: \(shortID) ist bereits geschlossen – nichts beantwortet.")
        case let .forbidden(reason): .rejected(reason)
        case let .open(target) where !target.answerable:
            .rejected("NOT_ANSWERABLE: \(shortID) nimmt keine Antwort an (kein offener Rückfrage-Dialog).")
        case let .open(target):
            switch resolveOption(item.answer, options: target.options) {
            case let .resolved(resolved): .ready(target: target, answer: resolved)
            case let other: .rejected(optionRefusal(shortID: shortID, raw: item.answer, resolution: other) ??
                    "Ungültig.")
            }
        }
        return .init(raw: item.raw, shortID: shortID, answer: ans, outcome: outcome)
    }

    static func closedRetryCompatible(typed: String?, stored: String?) -> Bool {
        guard let typed, let stored else { return false }
        let key = comparable(typed), saved = comparable(stored)
        guard key != saved else { return true }
        let isYes = key == "ja" || key == "yes", isNo = key == "nein" || key == "no"
        if isYes || isNo {
            return !(isYes ? ["nein", "no"] : ["ja", "yes"]).contains {
                saved == $0 || saved.hasPrefix($0 + " ") || saved.hasPrefix($0 + ",")
            }
        }
        guard typed.count == 1 || typed.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        guard let range = stored.range(of: #"^\(?([1-9]|[A-Za-z])[\).:]\s+"#, options: .regularExpression)
        else { return true }
        return typed.uppercased() == stored[range].filter { $0.isLetter || $0.isNumber }.uppercased()
    }

    static func rangeLabel(_ count: Int, _ letter: Bool) -> String {
        letter ? "A–\(UnicodeScalar(64 + max(1, min(count, 26))).map { String(Character($0)) } ?? "Z")" : "1–\(count)"
    }

    static func resolveByPosition(_ text: String, options: [String]) -> OptionResolution? {
        if text.allSatisfy({ $0.isASCII && $0.isNumber }) {
            guard let value = Int(text), (1 ... options.count).contains(value)
            else { return .outOfRange(count: options.count, isLetter: false) }
            return .resolved(options[value - 1])
        }
        guard text.count == 1, let scalar = text.uppercased().unicodeScalars.first,
              (65 ... 90).contains(scalar.value) else { return nil }
        let idx = Int(scalar.value - 65)
        return idx < options.count ? .resolved(options[idx]) : .outOfRange(count: options.count, isLetter: true)
    }

    static func resolveMatch(_ text: String, labels: [(option: String, label: String)]) -> OptionResolution {
        let key = comparable(text)
        guard !key.isEmpty else { return .resolved(text) }
        let yes = key == "ja" || key == "yes", no = key == "nein" || key == "no"
        let aliases: Set<String> = yes ? ["ja", "yes"] : no ? ["nein", "no"] : [key]
        let pick = { (hits: [String]) -> OptionResolution? in
            hits.count == 1 ? .resolved(hits[0]) : hits.count > 1 ? .ambiguous(hits) : nil
        }
        if let exact = pick(labels.filter {
            aliases.contains(comparable($0.option)) || aliases.contains(comparable($0.label))
        }.map(\.option)) {
            return exact
        }
        if yes || no {
            let primary = yes ? ["ja", "yes"] : ["nein", "no"]
            let syn = yes ? ["freigeben", "erlauben", "zustimmen", "allow", "approve"]
                : ["ablehnen", "abbrechen", "verweigern", "deny", "reject", "cancel"]
            let byPrefix: ([String]) -> [String] = { prefixes in
                labels.filter { row in
                    let lbl = comparable(row.label)
                    return prefixes.contains {
                        lbl.hasPrefix($0) && lbl.dropFirst($0.count).first.map { !$0.isLetter && !$0.isNumber } ?? true
                    }
                }.map(\.option)
            }
            return pick(byPrefix(primary)) ?? pick(byPrefix(syn)) ?? .resolved(text)
        }
        let wordPat = #"(?<!\p{L})"# + NSRegularExpression.escapedPattern(for: key) + #"(?!\p{L})"#
        let byWord = labels.filter { comparable($0.label).range(of: wordPat, options: .regularExpression) != nil }
        return pick(labels.filter { comparable($0.label).hasPrefix(key) }.map(\.option))
            ?? pick(byWord.map(\.option)) ?? .resolved(text)
    }

    static func comparable(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!")))
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}
