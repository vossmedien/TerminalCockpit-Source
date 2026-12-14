import Foundation

/// What a history row is about. The raw values are the event words of the web history (relay table
/// `events(at, kind, …)`) where one exists, so Mac and web name the same thing alike.
public enum ActivityTimelineKind: String, CaseIterable, Codable, Hashable, Sendable {
    /// A delegation was handed to a worker.
    case task = "delegation_started"
    /// A lead's acceptance decision (`LeadHandbackReceipt.decisions`).
    case decision
    /// An automatic Jev verdict that acted (user decision 21.11.2026: own kind and filter, shown by default).
    case jevDecision = "decision_jev"
    /// A worker finished: its completion record, or its report while no record exists yet.
    case completion
    /// A release candidate of the release channel.
    case release
    /// A mirrored session reply or user-requested report.
    case message

    /// The order of the kind filter and of a chain.
    public static let filterOrder: [Self] = [.task, .jevDecision, .decision, .completion, .release, .message]

    public var label: String {
        switch self {
        case .task: "Auftrag"
        case .decision: "Entscheidung"
        case .jevDecision: "Entscheidung · Jev"
        case .completion: "Abschluss"
        case .release: "Release"
        case .message: "Nachricht"
        }
    }
}

/// The state a row reports; `nil` on rows that have none (a message, a started task).
public enum ActivityTimelineResult: String, Codable, Hashable, Sendable {
    case success, partial, aborted
    case accepted, changesRequested, held
    case pending, delivered, rejected
}

/// One row of the history: a projection of an existing record, never stored on its own.
public struct ActivityTimelineEvent: Codable, Hashable, Identifiable, Sendable {
    /// Stable per source record, prefixed by its kind (`completion|<delegation>`, `release|<candidate>`).
    public let id: String
    public var at: Date
    public var kind: ActivityTimelineKind
    public var project: String
    public var projectID: String?
    public var sessionID: String?
    /// The delegations this row belongs to; a release can carry several.
    public var delegationIDs: [String]
    /// Join keys to rows of other sources (`branch:<name>`, `decision:<uuid>`); the timeline adopts a
    /// row's delegations through them when the row does not name one itself.
    public var references: Set<String>
    public var title: String
    public var detail: String?
    public var result: ActivityTimelineResult?

    public init(
        id: String, at: Date, kind: ActivityTimelineKind, project: String, title: String,
        projectID: String? = nil, sessionID: String? = nil, delegationIDs: [String] = [],
        references: Set<String> = [], detail: String? = nil, result: ActivityTimelineResult? = nil,
    ) {
        self.id = id
        self.at = at
        self.kind = kind
        self.project = project
        self.title = title
        self.projectID = projectID
        self.sessionID = sessionID
        self.delegationIDs = delegationIDs
        self.references = references
        self.detail = detail
        self.result = result
    }

    public static func branchReference(_ branch: String) -> String {
        "branch:" + branch
    }

    public static func decisionReference(_ id: String) -> String {
        "decision:" + id.lowercased()
    }

    /// Case- and diacritic-insensitive match over the words a person searches for.
    func matches(search: String) -> Bool {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        let haystack = [title, detail ?? "", project, kind.label] + delegationIDs
        return haystack.contains { $0.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}
