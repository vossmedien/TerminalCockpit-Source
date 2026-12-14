import CoreDomain

enum SidebarDestination: Hashable {
    /// The session grid over every project; the start view.
    case allProjects
    case favorites
    case recent
    case project(ProjectID)
    /// The agents workspace: coordinator conversation and decisions.
    case agents
    /// The general history: tasks, decisions, completions, releases and messages (⌘Y).
    case history

    /// Stable, written-out key for per-view storage such as `arrangedColumnsByView` (TC#78). It is
    /// the exact text the runtime reflection printed before, so stored arrangements stay readable,
    /// but it is built without reflection: bodies read it on every evaluation.
    var storageKey: String {
        switch self {
        case .allProjects: "allProjects"
        case .favorites: "favorites"
        case .recent: "recent"
        case let .project(id): "project(CoreDomain.ProjectID(rawValue: \(id.rawValue.uuidString)))"
        case .agents: "agents"
        case .history: "history"
        }
    }
}
