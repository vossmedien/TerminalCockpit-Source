import Foundation
import ReleaseChannelFeature

enum SessionActivityFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case working
    case subagents
    case background
    case waiting
    case limited
    case blocked
    case paused = "nativePaused"
    case ready
    case done
    // The old "paused" preference meant a stopped process, not a paused native Goal.
    case stopped = "paused"
    case failed
    case checking
    case unavailable
    case sleeping
    case resourceWaiting
    case resourceUnknown
    case scopeStopped

    var id: Self {
        self
    }

    var title: String {
        if self == .scopeStopped {
            return String(localized: "Bereich gestoppt", bundle: .main)
        }
        return representativeStatus?.shortTitle ?? String(localized: "Alle", bundle: .main)
    }

    var symbol: String {
        representativeStatus?.symbol ?? "line.3.horizontal.decrease"
    }

    init(status: SessionStatus) {
        switch status {
        case .subagents: self = .subagents
        case .background: self = .background
        case .scopeStopped: self = .scopeStopped
        case .outOfCredit: self = .blocked
        default: self = Self.filtersByStatus[status] ?? .checking
        }
    }

    func apply(to sessions: [WorkspaceSession], status: (WorkspaceSession) -> SessionStatus) -> [WorkspaceSession] {
        guard self != .all else { return sessions }
        return sessions.filter { Self(status: status($0)) == self }
    }

    /// Count the same project/search/open-tile scope before applying the selected status filter.
    static func counts(
        to sessions: [WorkspaceSession], status: (WorkspaceSession) -> SessionStatus,
    ) -> [Self: Int] {
        var counts = Dictionary(uniqueKeysWithValues: allCases.map { ($0, 0) })
        counts[.all] = sessions.count
        for session in sessions {
            counts[Self(status: status(session)), default: 0] += 1
        }
        return counts
    }

    fileprivate var representativeStatus: SessionStatus? {
        Self.filtersByStatus.first { $0.value == self }?.key
    }

    private static let filtersByStatus: [SessionStatus: Self] = [
        .working: .working, .subagents(0): .subagents, .background(0): .background, .waiting: .waiting,
        .limited: .limited, .blocked: .blocked, .paused: .paused, .ready: .ready, .done: .done,
        .stopped: .stopped, .failed: .failed, .checking: .checking, .unavailable: .unavailable,
        .sleeping: .sleeping, .resourceWaiting: .resourceWaiting, .resourceUnknown: .resourceUnknown,
        .scopeStopped(nil): .scopeStopped,
    ]
}

/// Persisted OR selection over the existing shared status categories, including an explicit empty choice.
struct SessionActivitySelection: Equatable, Sendable {
    var selected: Set<SessionActivityFilter>

    init(_ selected: Set<SessionActivityFilter>) {
        self.selected = selected.contains(.all) ? Set(SessionActivityFilter.allCases.filter { $0 != .all }) : selected
    }

    init(rawValue: String) {
        if let legacy = SessionActivityFilter(rawValue: rawValue) {
            self.init([legacy])
        } else if rawValue.hasPrefix("v2:") {
            let tokens = rawValue.dropFirst(3).split(separator: ",")
            let filters = tokens.compactMap { SessionActivityFilter(rawValue: String($0)) }
            self = filters.count == tokens.count ? Self(Set(filters)) : .standard
        } else {
            self = .standard
        }
    }

    static let all = Self([.all])
    static let standard = Self([.working, .subagents, .background, .waiting, .blocked])

    /// A project selected in the sidebar must show its terminal tiles when the default
    /// selection would otherwise hide every one. Explicit custom filters stay untouched.
    func revealingProjectOnNavigation(
        _ sessions: [WorkspaceSession], status: (WorkspaceSession) -> SessionStatus,
    ) -> Self {
        guard self == .standard, !sessions.isEmpty, apply(to: sessions, status: status).isEmpty else { return self }
        return .all
    }

    var rawValue: String {
        "v2:" + SessionActivityFilter.allCases.filter { selected.contains($0) }.map(\.rawValue).joined(separator: ",")
    }

    var title: String {
        if self == .all {
            return String(localized: "Alle", bundle: .main)
        }
        if self == .standard {
            return String(localized: "Standard", bundle: .main)
        }
        if selected.count == 1, let filter = selected.first {
            return filter.title
        }
        return String(localized: "\(selected.count) Status", bundle: .main)
    }

    func apply(to sessions: [WorkspaceSession], status: (WorkspaceSession) -> SessionStatus) -> [WorkspaceSession] {
        guard self != .all else { return sessions }
        return sessions.filter { selected.contains(SessionActivityFilter(status: status($0))) }
    }
}

enum WorkspaceSessionFilter {
    static func apply(
        to sessions: [WorkspaceSession],
        destination: SidebarDestination,
        query: String,
    ) -> [WorkspaceSession] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = sessions.filter { session in
            let matchesProject = switch destination {
            case .allProjects: true
            case .favorites: false
            case .recent: true
            case .agents, .history: true
            case let .project(projectID): session.projectID == projectID
            }
            let matchesSearch = trimmedQuery.isEmpty
                || session.project.localizedCaseInsensitiveContains(trimmedQuery)
                || session.session.localizedCaseInsensitiveContains(trimmedQuery)
            return matchesProject && matchesSearch
        }
        if destination == .recent {
            return Array(filtered.sorted { $0.displayedActivityAt > $1.displayedActivityAt }.prefix(10))
        }
        return filtered
    }
}
