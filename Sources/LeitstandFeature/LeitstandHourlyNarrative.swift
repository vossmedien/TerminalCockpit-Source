import Foundation

public extension LeitstandHourlyReport {
    /// Structured German prose of the last hour (TC#339), built by the relay. Optional so older relays and
    /// clients keep decoding. An hour without activity carries the fixed `headline` and no sections.
    struct Narrative: Codable, Equatable, Sendable {
        public struct Section: Codable, Equatable, Sendable {
            public var project: String
            public var summary: String
            public var done: [String]?
            public var ready: [String]?
            public var open: [String]?

            /// The non-empty item groups in reading order, with their German heading.
            public var groups: [Group] {
                [(Group.Kind.done, done), (.ready, ready), (.waiting, open)].compactMap { kind, items in
                    let lines = (items ?? []).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    return lines.isEmpty ? nil : Group(kind: kind, items: lines)
                }
            }
        }

        /// The fixed line of an hour without completions; no model is asked for it.
        public static let emptyHourLine = "In der letzten Stunde keine neuen Abschlüsse."

        public var at: Double?
        /// `deterministic` (0 tokens, from the `cockpit_report` summaries) or `model`.
        public var source: String?
        public var headline: String
        public var sections: [Section]

        public init(at: Double? = nil, source: String? = nil, headline: String, sections: [Section] = []) {
            self.at = at
            self.source = source
            self.headline = headline
            self.sections = sections
        }

        public var isModelWritten: Bool {
            source == "model"
        }

        public var isEmptyHour: Bool {
            sections.isEmpty
        }

        /// False for a narrative the relay sent without readable text; the cards then show only the numbers.
        public var hasContent: Bool {
            !headline.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !sections.isEmpty
        }

        /// Where the text comes from, for the caption under the title.
        public var sourceLabel: String {
            isModelWritten ? "Text vom Modell zusammengefasst" : "Text aus den Worker-Berichten, ohne Modell"
        }
    }
}

public extension LeitstandHourlyReport.Narrative {
    struct Group: Equatable, Sendable {
        public enum Kind: String, Sendable {
            case done, ready, waiting

            public var title: String {
                switch self {
                case .done: "Erledigt"
                case .ready: "Live / prüfbereit"
                case .waiting: "Offen / wartet auf dich"
                }
            }
        }

        public var kind: Kind
        public var items: [String]

        public init(kind: Kind, items: [String]) {
            self.kind = kind
            self.items = items
        }
    }
}

/// An optional addition must never hide the numbers: a malformed `narrative` decodes to what it can read
/// instead of failing the whole report (older relays send none, a newer one might send partial fields).
public extension LeitstandHourlyReport.Narrative {
    init(from decoder: any Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        at = container.flatMap { try? $0.decodeIfPresent(Double.self, forKey: .at) }
        source = container.flatMap { try? $0.decodeIfPresent(String.self, forKey: .source) }
        headline = container.flatMap { try? $0.decodeIfPresent(String.self, forKey: .headline) } ?? ""
        let lossy = container.flatMap { try? $0.decodeIfPresent([LossySection].self, forKey: .sections) }
        sections = (lossy ?? []).compactMap(\.section)
    }
}

public extension LeitstandHourlyReport.Narrative.Section {
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let text = { (key: CodingKeys) in (try? container.decodeIfPresent(String.self, forKey: key)) ?? nil }
        let list = { (key: CodingKeys) in (try? container.decodeIfPresent([String].self, forKey: key)) ?? nil }
        project = text(.project) ?? ""
        summary = text(.summary) ?? ""
        done = list(.done)
        ready = list(.ready)
        open = list(.open)
    }
}

/// One section that may fail on its own without dropping its neighbours.
private struct LossySection: Decodable {
    let section: LeitstandHourlyReport.Narrative.Section?

    init(from decoder: any Decoder) throws {
        let decoded = try? LeitstandHourlyReport.Narrative.Section(from: decoder)
        section = decoded.flatMap { $0.project.isEmpty && $0.summary.isEmpty ? nil : $0 }
    }
}
