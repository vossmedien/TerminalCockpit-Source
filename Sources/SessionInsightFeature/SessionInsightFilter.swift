import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// Narrows and pages `cockpit_sessions`: `scope=all` returned ~80 KB for 131 tiles, beyond the MCP
/// output limit (17.10.2026). Without arguments the answer keeps its format but is bounded.
public struct SessionInsightFilter: Equatable, Sendable {
    public enum Role: String, Sendable {
        case lead, worker, chat, other
    }

    /// Full listing per page without explicit `limit`; the compact one-line format allows more.
    public static let defaultLimit = 40
    public static let compactDefaultLimit = 200
    public static let maximumLimit = 500

    /// Project ID or name (case-insensitive, part of the name suffices).
    public var project: String?
    /// The stable status key (working, ready, done …) or its German word.
    public var status: String?
    public var role: Role?
    /// claude, codex, deepseek …
    public var provider: String?
    public var compact = false
    public var offset = 0
    public var limit: Int?

    public init(
        project: String? = nil, status: String? = nil, role: Role? = nil, provider: String? = nil,
        compact: Bool = false, offset: Int = 0, limit: Int? = nil,
    ) {
        self.project = project
        self.status = status
        self.role = role
        self.provider = provider
        self.compact = compact
        self.offset = offset
        self.limit = limit
    }

    public var pageSize: Int {
        min(max(limit ?? (compact ? Self.compactDefaultLimit : Self.defaultLimit), 1), Self.maximumLimit)
    }

    public func matches(_ entry: SessionInsightEntry) -> Bool {
        if let project = Self.folded(project), Self.folded(entry.projectID) != project,
           Self.folded(entry.project)?.contains(project) != true {
            return false
        }
        if let status = Self.folded(status), Self.folded(entry.status) != status,
           Self.folded(SessionInsightReport.status(entry))?.hasPrefix(status) != true {
            return false
        }
        if let provider = Self.folded(provider), Self.folded(entry.provider)?.hasPrefix(provider) != true {
            return false
        }
        return role.map { Self.role(of: entry) == $0 } ?? true
    }

    public static func role(of entry: SessionInsightEntry) -> Role {
        if entry.projectLeadBindingID != nil {
            return .lead
        }
        let role = entry.role ?? ""
        // The display wording disappears once the worker reports; it remains only for older snapshots.
        if entry.workerDelegationID != nil || role.contains("Worker für") {
            return .worker
        }
        if role.contains("Chat") {
            return .chat
        }
        return .other
    }

    /// The requested page and the number of all matching sessions.
    public func page(_ entries: [SessionInsightEntry]) -> (shown: [SessionInsightEntry], total: Int) {
        let matching = entries.filter(matches)
        let start = min(max(offset, 0), matching.count)
        return (Array(matching[start...].prefix(pageSize)), matching.count)
    }

    /// One line per session: short ID, name, role, provider/model, status and project.
    public static func compactLine(_ entry: SessionInsightEntry, isCaller: Bool) -> String {
        let model = entry.model.map { "/\($0)" } ?? ""
        let mode = entry.agentMode.map { " · \($0)" } ?? ""
        return "\(entry.shortID) · \(entry.name)\(isCaller ? " (du)" : "") · \(role(of: entry).rawValue) · "
            + "\(entry.provider)\(model)\(mode) · \(SessionInsightReport.status(entry)) · "
            + "\(entry.project) · \(entry.id)"
    }

    private static func folded(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
