import CoreDomain
import Foundation
import PersistenceAPI

/// Remembered worktree registrations and resolved path owners for `CockpitWorktrees`. The companion
/// tick resolved every session against every project and read the registrations from user defaults
/// per call (sample of build 1604: `CockpitWorktrees.project` ~460 of 3,544 main-thread samples).
/// Results are dropped when the project roots or the defaults suite differ, when `remember` writes a
/// registration, and after `lifetime`.
/// Ceiling: a registration written to the defaults key outside `remember` (no such writer in the app)
/// and a symlink changed on disk show after at most `lifetime` (plus the path resolution's own
/// 30 s); an event source for the key would be the upgrade.
@MainActor
enum CockpitWorktreeResolution {
    static let lifetime: Duration = .seconds(30)

    private struct Registrations {
        let defaults: UserDefaults
        let stored: [String: String]
        let at: ContinuousClock.Instant
    }

    private struct Root: Equatable {
        let id: ProjectID
        let path: String
    }

    private struct Owners {
        let defaults: UserDefaults
        let roots: [Root]
        let at: ContinuousClock.Instant
        /// Index into the projects the owners were resolved for; `nil` when no project owns the path.
        var indices: [String: Int?] = [:]
    }

    private static var registrations: [Registrations] = []
    private static var owners: [Owners] = []

    /// Whether a path lies inside a project root or a registered worktree, kept per path while the
    /// project roots stay the same. A new project changes the roots and a new registration calls
    /// `invalidate`, so neither is ever answered from an older verdict; `lifetime` bounds the rest.
    /// Ceiling: a registration written outside `remember` shows after at most `lifetime`.
    private struct Coverage {
        var roots: [String] = []
        var at: ContinuousClock.Instant = .now
        var verdicts: [String: Bool] = [:]
    }

    private static var coverage = Coverage()
    static let coverageLifetime: Duration = .seconds(60)

    static func covers(
        path: String, roots: [String], now: ContinuousClock.Instant = .now, resolve: () -> Bool,
    ) -> Bool {
        if coverage.roots != roots || now - coverage.at >= coverageLifetime {
            coverage = Coverage(roots: roots, at: now)
        }
        if let known = coverage.verdicts[path] {
            return known
        }
        let verdict = resolve()
        coverage.verdicts[path] = verdict
        return verdict
    }

    static func invalidate() {
        registrations.removeAll()
        owners.removeAll()
        coverage = Coverage()
    }

    static func registrations(
        in defaults: UserDefaults, now: ContinuousClock.Instant = .now, read: () -> [String: String],
    ) -> [String: String] {
        if let entry = registrations.first(where: { $0.defaults === defaults }), now - entry.at < lifetime {
            return entry.stored
        }
        let stored = read()
        registrations.removeAll { $0.defaults === defaults }
        // Tests use their own suites; the app uses `.standard`.
        if registrations.count >= 8 {
            registrations.removeFirst()
        }
        registrations.append(Registrations(defaults: defaults, stored: stored, at: now))
        return stored
    }

    static func owner(
        of directory: URL, projects: [PersistedProject], defaults: UserDefaults,
        now: ContinuousClock.Instant = .now, resolve: () -> PersistedProject?,
    ) -> PersistedProject? {
        let key = directory.path
        let slot = owners.firstIndex { entry in
            entry.defaults === defaults && now - entry.at < lifetime && entry.roots.count == projects.count
                && zip(entry.roots, projects).allSatisfy { $0.id == $1.id && $0.path == $1.canonicalPath }
        }
        if let slot, let cached = owners[slot].indices[key] {
            return cached.map { projects[$0] }
        }
        let owner = resolve()
        let index = owner.flatMap { owner in projects.firstIndex { $0 == owner } }
        if let slot {
            owners[slot].indices[key] = .some(index)
        } else {
            // Callers pass the listed projects or all projects (with the chat container): a few lists.
            owners.removeAll { $0.defaults === defaults && now - $0.at >= lifetime }
            if owners.count >= 4 {
                owners.removeFirst()
            }
            var fresh = Owners(
                defaults: defaults, roots: projects.map { Root(id: $0.id, path: $0.canonicalPath) }, at: now,
            )
            fresh.indices[key] = .some(index)
            owners.append(fresh)
        }
        return owner
    }
}
