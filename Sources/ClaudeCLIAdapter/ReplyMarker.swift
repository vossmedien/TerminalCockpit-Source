import Foundation

/// The reply convention of project leads and workers (ADR 0037): a reply that did not do what it was
/// asked, did it another way, hit a blocker or needs the user's decision starts with one of these
/// lines. Plain text any CLI writes (ADR 0025). A lead that routed two tasks around a failed
/// orchestration to its own subagents said so only in prose, and the user learned of it by chance
/// (vsmBooking, 13.10.2026).
public enum ReplyMarker: String, CaseIterable, Sendable {
    case notDone, deviation, blocker, decision

    public var symbol: String {
        switch self {
        case .notDone, .deviation: "⚠︎"
        case .blocker: "⛔"
        case .decision: "❓"
        }
    }

    /// The German label first, as the convention writes it, then the English one.
    public var labels: [String] {
        switch self {
        case .notDone: ["Nicht ausgeführt", "Not done"]
        case .deviation: ["Abweichung", "Deviation"]
        case .blocker: ["Blocker", "Blocked"]
        case .decision: ["Entscheidung", "Decision"]
        }
    }

    /// "⚠︎ Abweichung:", the line as the convention writes it.
    public var line: String {
        "\(symbol) \(labels[0]):"
    }

    public struct Found: Equatable, Sendable {
        public let marker: ReplyMarker
        /// What the marked line says, or the paragraph the heuristic found.
        public let text: String
        /// Read from the wording, without a marker (`inferredDeviation`).
        public var isInferred = false

        public init(marker: ReplyMarker, text: String, isInferred: Bool = false) {
            self.marker = marker
            self.text = text
            self.isInferred = isInferred
        }
    }

    /// The marked line of a reply; a decision before the others. Only a line that starts with one of
    /// the symbols and a label counts, outside quotes and code blocks: "**Blocker:** keiner" is none.
    public static func find(in reply: String) -> Found? {
        let lines = reply.components(separatedBy: .newlines)
        var found: [Found] = []
        var inCode = false
        for (index, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                inCode.toggle()
            }
            guard !inCode, !line.hasPrefix(">"), let (marker, text) = parse(line) else { continue }
            let next = lines[(index + 1)...].first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            found.append(Found(marker: marker, text: text.isEmpty ? plain(next ?? "") : text))
        }
        return found.first { $0.marker == .decision } ?? found.first
    }

    private static func parse(_ line: String) -> (ReplyMarker, String)? {
        var rest = plain(String(String.UnicodeScalarView(line.unicodeScalars.filter {
            $0 != "\u{FE0E}" && $0 != "\u{FE0F}"
        })))
        guard let symbol = ["⚠", "⛔", "❓"].first(where: rest.hasPrefix) else { return nil }
        rest = plain(String(rest.dropFirst(symbol.count)))
        for marker in allCases {
            for label in marker.labels where rest.lowercased().hasPrefix(label.lowercased()) {
                let raw = String(rest.dropFirst(label.count))
                var after = plain(raw)
                // A decision's tag before the colon still marks the line: "❓ Entscheidung W0-F: …" asked
                // the user in build 1993 and is the only wait left once prose no longer counts (TC#142).
                // One token in capitals or digits after a whole word: "❓ Entscheidungen offen:",
                // "❓ Entscheidung getroffen:" and "⛔ Blocker gelöst:" are none.
                if marker == .decision, !after.hasPrefix(":"),
                   raw.drop(while: { "*_".contains($0) }).first?.isWhitespace == true,
                   let tag = after.range(of: #"^[A-Z0-9][A-Za-z0-9#._/-]{0,15}\*{0,2}:"#, options: .regularExpression) {
                    after = String(after[after.index(before: tag.upperBound)...])
                }
                guard after.hasPrefix(":") else { continue }
                return (marker, plain(String(after.dropFirst())))
            }
        }
        return nil
    }

    /// Without list dashes, headings and bold stars around the words.
    private static func plain(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: "*_#- ").union(.whitespaces))
    }

    /// A project lead's reply without a marker that reports a failure together with a way around it:
    /// "Die Orchestrierung ist ausgefallen … direkt an zwei eigene Hintergrund-Subagenten vergeben".
    /// Both in one paragraph; either alone is a plan or a status ("stattdessen prüft er …"). Three of
    /// 1700 lead turn ends hit, all three deviations; none of 1914 worker turn ends (13.10.2026,
    /// ADR 0037). A deliberate ceiling: German and English wording only; the marker is the contract.
    public static func inferredDeviation(in reply: String) -> Found? {
        for paragraph in reply.components(separatedBy: "\n\n") {
            let text = paragraph.lowercased()
            guard failures.contains(where: { text.range(of: $0, options: .regularExpression) != nil }),
                  workarounds.contains(where: { text.range(of: $0, options: .regularExpression) != nil })
            else { continue }
            return Found(marker: .deviation, text: plain(paragraph), isInferred: true)
        }
        return nil
    }

    private static let failures = [
        #"ist ausgefallen"#, #"ausgefallen (ist|war)"#, #"konnte (ich |er |sie )?(sie |ihn |es |das )?nicht\b"#,
        #"konnten (wir |sie )?nicht\b"#, #"nicht starten können"#, #"nicht gestartet"#, #"fehlgeschlagen"#,
        #"nicht erreichbar"#, #"\bfailed\b"#, #"\bcould not\b"#, #"\bcouldn't\b"#, #"\bwas down\b"#,
    ]

    private static let workarounds = [
        #"\bstattdessen\b"#, #"\bzurückgezogen\b"#, #"\bumgangen\b"#, #"\bumgehung\b"#, #"\binstead\b"#,
        #"\bworkaround\b"#, #"\bselbst (übernommen|erledigt|ausgeführt|gemacht)"#,
        #"eigene[nm]? (hintergrund-)?subagent"#,
    ]
}

public extension ClaudeTranscript {
    /// Every completed assistant record, even if another turn has already started after it.
    /// The consumer deduplicates notices by native record ID.
    var finishedReplies: [Message] {
        messages.filter { $0.role == .assistant && $0.endsTurn && !$0.text.isEmpty }
    }

    /// The reply that ended the last turn, while no turn runs: what the reply convention marks, whether
    /// or not a goal carries the session on.
    var finishedReply: Message? {
        guard !isWorking, let last = messages.last, last.role == .assistant, last.endsTurn,
              !last.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return last
    }
}
