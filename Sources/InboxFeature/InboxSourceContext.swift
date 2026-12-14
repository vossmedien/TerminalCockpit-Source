import AutomationDomain
import CoreDomain
import Foundation

/// A read-only snapshot supplied by composition, never source state or action authority.
public struct InboxSourceContext: Equatable, Sendable {
    public struct Session: Equatable, Sendable {
        public let name: String
        public let projectID: ProjectID
        public let accountID: AccountID
        public let threadID: String?

        public init(name: String, projectID: ProjectID, accountID: AccountID, threadID: String?) {
            self.name = name
            self.projectID = projectID
            self.accountID = accountID
            self.threadID = threadID
        }
    }

    private let projectNames: [ProjectID: String]
    private let sessions: [SessionID: Session]
    private let hasSnapshot: Bool

    /// The default means context was not supplied, not that all original sources disappeared.
    public init() {
        projectNames = [:]
        sessions = [:]
        hasSnapshot = false
    }

    /// Build these maps once per canonical source snapshot, not by querying for each row.
    public init(projectNames: [ProjectID: String], sessions: [SessionID: Session]) {
        self.projectNames = projectNames
        self.sessions = sessions
        hasSnapshot = true
    }

    struct Presentation: Equatable, Sendable {
        enum Binding: Equatable, Sendable {
            case notSupplied, noSession, unavailable, changed, incomplete, matching
        }

        let project: String
        let session: String
        let binding: Binding
    }

    func label(for source: InboxSource) -> String {
        guard hasSnapshot else { return source.label }
        let context = presentation(for: source)
        return context.project + " · " + context.session
    }

    func presentation(for source: InboxSource) -> Presentation {
        let project = projectName(for: source)
        guard let id = source.sessionID else {
            return .init(project: project, session: "Keine Session zugeordnet", binding: .noSession)
        }
        guard hasSnapshot else {
            return .init(project: project, session: "Sessionname nicht geladen", binding: .notSupplied)
        }
        guard let session = sessions[id] else {
            return .init(project: project, session: "Ursprüngliche Session nicht verfügbar", binding: .unavailable)
        }
        guard source.projectID == nil || source.projectID == session.projectID,
              source.accountID == nil || source.accountID == session.accountID,
              source.threadID == nil || source.threadID == session.threadID else {
            return .init(project: project, session: "Ursprüngliche Sessionbindung geändert", binding: .changed)
        }
        guard source.projectID != nil, source.accountID != nil,
              let thread = source.threadID, !thread.isEmpty else {
            return .init(project: project, session: "Originalbindung nicht vollständig", binding: .incomplete)
        }
        let name = Self.name(session.name)
        return .init(project: project, session: name.isEmpty ? "Sessionname fehlt" : name, binding: .matching)
    }

    private func projectName(for source: InboxSource) -> String {
        guard let id = source.projectID else { return "Kein Projekt zugeordnet" }
        guard hasSnapshot else { return "Projektname nicht geladen" }
        guard let value = projectNames[id] else { return "Ursprüngliches Projekt nicht verfügbar" }
        let name = Self.name(value)
        return name.isEmpty ? "Projektname fehlt" : name
    }

    private static func name(_ value: String) -> String {
        String(value.prefix(240)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
