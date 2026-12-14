import CoreDomain
import Foundation

/// TC#309: what the board start ("Starten" and the overdue start) honours per project. A lead pauses
/// and releases the board start of its own project and stores the project's mandatory rules through
/// `cockpit_project_update`; every board-start briefing of that project then carries the rules verbatim.
/// App-owned state, never written into the project's folder, so no project repository changes.
@MainActor
final class CockpitBoardStartSettings {
    struct Project: Codable, Equatable, Sendable {
        /// While true, the board start opens no ticket of this project.
        var paused = false
        /// Mandatory rules, verbatim; empty for none.
        var rules = ""
    }

    /// Keyed by the lowercased project UUID.
    typealias State = [String: Project]

    static let persistenceName = "CockpitBoardStartSettings.v1"
    static let shared = CockpitBoardStartSettings(
        load: {
            guard let data = UserDefaults.cockpit.data(forKey: persistenceName) else { return [:] }
            return try JSONDecoder().decode(State.self, from: data)
        },
        persist: { state in
            try UserDefaults.cockpit.set(JSONEncoder().encode(state), forKey: persistenceName)
        },
    )

    private(set) var state: State
    /// An unreadable record: whether a project is paused is unknown, so every project counts as paused.
    private(set) var loadFailed = false
    private let persist: @MainActor (State) throws -> Void

    init(load: @MainActor () throws -> State, persist: @escaping @MainActor (State) throws -> Void) {
        self.persist = persist
        do {
            state = try load()
        } catch {
            state = [:]
            loadFailed = true
        }
    }

    func project(_ id: ProjectID) -> Project {
        state[Self.key(id)] ?? Project()
    }

    func isPaused(_ id: ProjectID) -> Bool {
        loadFailed || project(id).paused
    }

    /// Changes only what is given; an empty `rules` clears them. Persisted before it takes effect.
    /// An unreadable record stays fail-closed: writing one project would drop every other project's pause and rules.
    func update(_ id: ProjectID, paused: Bool?, rules: String?) throws {
        guard !loadFailed else { throw CocoaError(.fileReadCorruptFile) }
        var next = state
        var settings = project(id)
        settings.paused = paused ?? settings.paused
        settings.rules = rules ?? settings.rules
        next[Self.key(id)] = settings == Project() ? nil : settings
        try persist(next)
        state = next
    }

    /// The briefing a board start hands its worker: the project's rules first, under a heading of their own.
    func briefing(_ body: String, project id: ProjectID) -> String {
        let rules = project(id).rules.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rules.isEmpty else { return body }
        return "## Projektvorgaben (Pflicht)\n\(rules)\n\n\(body)"
    }

    private static func key(_ id: ProjectID) -> String {
        id.rawValue.uuidString.lowercased()
    }
}
