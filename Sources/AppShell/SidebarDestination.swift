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
