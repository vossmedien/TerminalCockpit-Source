import CoreDomain
import Foundation
import Observation
import PersistenceAPI
import ReleaseChannelFeature

/// Pinned projects and the groups the user opened in the sidebar, kept across launches.
/// Groups start closed, so a long project list stays short until one is opened.
@MainActor
@Observable
final class CockpitSidebarOrganizer {
    static let shared = CockpitSidebarOrganizer()
    static let favoritesKey = "cockpit.sidebar.favorites"
    static let expandedKey = "cockpit.sidebar.expanded-groups"
    static let collapsedSectionsKey = "cockpit.sidebar.collapsed-sections"
    static let completionsKey = "cockpit.sidebar.project-completions"

    struct Completion: Codable, Equatable {
        let identity: String
        let quietSince: Date
        var closedAt: Date?
    }

    private(set) var favorites: Set<String>
    private(set) var expandedGroups: Set<String>
    /// Status sections start open, except "stopped".
    private(set) var collapsedSections: Set<String>
    private(set) var completions: [String: Completion]
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        favorites = Set(defaults.stringArray(forKey: Self.favoritesKey) ?? [])
        expandedGroups = Set(defaults.stringArray(forKey: Self.expandedKey) ?? [])
        collapsedSections = Set(defaults.stringArray(forKey: Self.collapsedSectionsKey) ?? [
            "stopped",
            "manually-stopped",
        ])
        completions = defaults.data(forKey: Self.completionsKey)
            .flatMap { try? JSONDecoder().decode([String: Completion].self, from: $0) } ?? [:]
    }

    /// Presentation only: no tile, native process, Goal or lead authority is changed.
    func observeCompletions(_ identities: [ProjectID: String], now: Date = Date()) {
        let updated = Dictionary(uniqueKeysWithValues: identities.map { project, identity in
            var value = Completion(identity: identity, quietSince: now)
            if let old = completions[project.rawValue.uuidString], old.identity == identity, old.quietSince <= now {
                value = old
            }
            if value.closedAt == nil, now.timeIntervalSince(value.quietSince) >= 30 * 60 {
                value.closedAt = now
            }
            return (project.rawValue.uuidString, value)
        })
        guard updated != completions, let data = try? JSONEncoder().encode(updated) else { return }
        defaults.set(data, forKey: Self.completionsKey)
        guard defaults.data(forKey: Self.completionsKey) == data else { return }
        completions = updated
    }

    func closedProjects(matching identities: [ProjectID: String]) -> Set<ProjectID> {
        Set(identities.compactMap { project, identity in
            guard let value = completions[project.rawValue.uuidString], value.identity == identity,
                  value.closedAt != nil else { return nil }
            return project
        })
    }

    func isSectionExpanded(_ section: String) -> Bool {
        !collapsedSections.contains(section)
    }

    func toggleSection(_ section: String) {
        if collapsedSections.remove(section) == nil {
            collapsedSections.insert(section)
        }
        defaults.set(collapsedSections.sorted(), forKey: Self.collapsedSectionsKey)
    }

    func isFavorite(_ project: ProjectID) -> Bool {
        favorites.contains(project.rawValue.uuidString)
    }

    func toggleFavorite(_ project: ProjectID) {
        let key = project.rawValue.uuidString
        if favorites.remove(key) == nil {
            favorites.insert(key)
        }
        defaults.set(favorites.sorted(), forKey: Self.favoritesKey)
    }

    func isExpanded(_ group: String) -> Bool {
        expandedGroups.contains(group)
    }

    func toggleGroup(_ group: String) {
        if expandedGroups.remove(group) == nil {
            expandedGroups.insert(group)
        }
        defaults.set(expandedGroups.sorted(), forKey: Self.expandedKey)
    }
}

/// Where a project with running sessions stands, most urgent first.
enum SidebarProjectActivity: Int, Comparable {
    /// A question, approval, failure or blocked Goal holds the project; rows retain the reason.
    case waiting
    /// Some session works, in the foreground or with subagents or background shells.
    case running
    /// Only the project's lead works; a live idle lead process does not count.
    case leadWorking
    /// Sessions are open but nothing runs: ready, done, held by a limit or not read yet.
    case idle
    /// Every open session finished its work (stopped tiles aside); nothing runs or waits.
    case finished
    /// Every open session is stopped; the project keeps its tiles but does nothing.
    case stopped
    /// A known, explicit user stop holds at least one of the stopped project's sessions.
    case manuallyStopped

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    static func isFinished(_ statuses: [SessionStatus]) -> Bool {
        statuses.contains(.done) && statuses.allSatisfy { $0 == .done || $0 == .stopped }
    }

    /// "1 fertig · 1 bereit" for a project whose most urgent session is done while others still rest
    /// open: such a project stays under "Offen" (`isFinished`), so its row must not claim plain
    /// "Fertig" (27.10.2026). Nil when every open session is done or stopped, or nothing is done.
    static func restingMixTitle(_ statuses: [SessionStatus]) -> String? {
        let done = statuses.count { $0 == .done }
        guard done > 0, !isFinished(statuses),
              statuses.allSatisfy({ $0.urgency >= SessionStatus.done.urgency }) else { return nil }
        let ready = statuses.count { $0 == .ready }
        let sleeping = statuses.count { $0 == .sleeping }
        let stopped = statuses.count {
            if case .scopeStopped = $0 {
                true
            } else {
                false
            }
        }
        let other = statuses.count { ![.done, .ready, .sleeping, .stopped].contains($0) } - stopped
        let parts = [
            String(localized: "\(done) fertig", bundle: .main),
            ready > 0 ? String(localized: "\(ready) bereit", bundle: .main) : nil,
            sleeping == 1 ? String(localized: "1 schläft", bundle: .main) : nil,
            sleeping > 1 ? String(localized: "\(sleeping) schlafen", bundle: .main) : nil,
            stopped > 0 ? String(localized: "\(stopped) gestoppt", bundle: .main) : nil,
            other > 0 ? String(localized: "\(other) offen", bundle: .main) : nil,
        ]
        return parts.compactMap(\.self).joined(separator: " · ")
    }

    /// Open stopped sessions remain idle; only an empty open-session list has no section.
    static func resolve(_ statuses: [SessionStatus]) -> Self? {
        statuses.compactMap { status -> Self? in
            switch status {
            case .waiting, .failed, .blocked, .outOfCredit: .waiting
            case .working, .subagents, .background: .running
            case .ready, .done, .checking, .unavailable, .limited, .paused, .stopped,
                 .scopeStopped, .sleeping, .resourceWaiting, .resourceUnknown: .idle
            }
        }.min()
    }
}

/// Status sections separate worker work, lead work and idle projects; pinned projects and folder
/// groups contain the remaining projects, each project once.
/// A filter replaces all of it with a flat list of matches.
struct SidebarProjectLayout {
    let waiting: [PersistedProject]
    let running: [PersistedProject]
    let leadWorking: [PersistedProject]
    let active: [PersistedProject]
    let finished: [PersistedProject]
    let stopped: [PersistedProject]
    let manuallyStopped: [PersistedProject]
    let favorites: [PersistedProject]
    let groups: [ProjectGroup]
    let matches: [PersistedProject]
    let isFiltering: Bool

    static func make(
        projects: [PersistedProject], query: String, activity: (PersistedProject) -> SidebarProjectActivity?,
        isFavorite: (PersistedProject) -> Bool, grouping: ([PersistedProject]) -> [ProjectGroup],
    ) -> Self {
        let isFiltering = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let filtered = isFiltering ? projects.filter { matches($0, query: query) } : projects
        let byName: (PersistedProject, PersistedProject) -> Bool = {
            let name = $0.name.localizedStandardCompare($1.name)
            if name != .orderedSame {
                return name == .orderedAscending
            }
            if $0.canonicalPath != $1.canonicalPath {
                return $0.canonicalPath < $1.canonicalPath
            }
            return $0.id.rawValue.uuidString < $1.id.rawValue.uuidString
        }
        var states: [ProjectID: SidebarProjectActivity] = [:]
        for project in filtered {
            states[project.id] = activity(project)
        }
        let open = { (project: PersistedProject, state: SidebarProjectActivity) in states[project.id] == state }
        let isOpen = { (project: PersistedProject) in states[project.id] != nil }
        let favorites = filtered.filter { isFavorite($0) && !isOpen($0) }.sorted(by: byName)
        let rest = filtered.filter { !isOpen($0) && !isFavorite($0) }
        return .init(
            waiting: filtered.filter { open($0, .waiting) }.sorted(by: byName),
            running: filtered.filter { open($0, .running) }.sorted(by: byName),
            leadWorking: filtered.filter { open($0, .leadWorking) }.sorted(by: byName),
            active: filtered.filter { open($0, .idle) }.sorted(by: byName),
            finished: filtered.filter { open($0, .finished) }.sorted(by: byName),
            stopped: filtered.filter { open($0, .stopped) }.sorted(by: byName),
            manuallyStopped: filtered.filter { open($0, .manuallyStopped) }.sorted(by: byName),
            favorites: favorites, groups: isFiltering ? [] : grouping(rest),
            matches: isFiltering ? filtered.sorted(by: byName) : [], isFiltering: isFiltering,
        )
    }

    /// Every word of the query appears in the name or the path, ignoring case and accents.
    static func matches(_ project: PersistedProject, query: String) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let haystack = "\(project.name) \(project.canonicalPath)"
        return words.allSatisfy { haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}
