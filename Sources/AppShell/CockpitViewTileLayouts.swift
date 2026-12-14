import CoreDomain
import Foundation
import PersistenceAPI

/// Tile sizes of project views, kept apart from the session grid (which is persisted with the
/// window layout), so arranging or resizing one view never changes another.
enum CockpitViewTileLayouts {
    /// Sizes in the persisted tile layout format, legacy and current records alike.
    static let key = "cockpit.grid.project-view-tile-layouts.v2"
    /// Weights and levels as `[view: [session: [weight, level]]]`, the only sizes older builds read.
    /// Every save writes them too, with weights that give those builds the same rows.
    static let legacyKey = "cockpit.grid.project-view-tile-layouts"

    private typealias LegacyTiles = [String: [Int]]

    /// A view whose legacy entry no longer matches what this build last wrote there was resized by
    /// an older build since; its sizes from there win, so no resize made in either build is lost.
    static func load(_ defaults: UserDefaults = .cockpit) -> [String: [UUID: SessionTileLayoutPreference]] {
        let older = defaults.data(forKey: legacyKey)
            .flatMap { try? JSONDecoder().decode([String: LegacyTiles].self, from: $0) } ?? [:]
        guard let data = defaults.data(forKey: key),
              let stored = try? JSONDecoder().decode([String: [PersistedSessionTileLayout]].self, from: data)
        else { return older.mapValues(preferences) }
        var result = stored.mapValues { tiles in
            Dictionary(tiles.map { ($0.sessionID.rawValue, SessionTileLayoutPreference($0)) }) { first, _ in
                first
            }
        }
        for (view, tiles) in older where tiles != legacyTiles(stored[view] ?? []) {
            result[view] = preferences(tiles)
        }
        return result
    }

    static func save(_ layouts: [String: [UUID: SessionTileLayoutPreference]], _ defaults: UserDefaults = .cockpit) {
        let stored = layouts.mapValues { tiles in
            tiles.map { $0.value.persisted(SessionID(rawValue: $0.key)) }
                .sorted { $0.sessionID.rawValue.uuidString < $1.sessionID.rawValue.uuidString }
        }
        guard let data = try? JSONEncoder().encode(stored),
              let older = try? JSONEncoder().encode(stored.mapValues(legacyTiles))
        else { return }
        defaults.set(data, forKey: key)
        defaults.set(older, forKey: legacyKey)
    }

    private static func legacyTiles(_ tiles: [PersistedSessionTileLayout]) -> LegacyTiles {
        Dictionary(tiles.map { ($0.sessionID.rawValue.uuidString, [$0.widthWeight, $0.heightLevel]) }) { first, _ in
            first
        }
    }

    private static func preferences(_ tiles: LegacyTiles) -> [UUID: SessionTileLayoutPreference] {
        Dictionary(tiles.compactMap { key, value in
            guard let id = UUID(uuidString: key), value.count == 2 else { return nil }
            return (id, SessionTileLayoutPreference(legacy: .init(widthWeight: value[0], heightLevel: value[1])))
        }) { first, _ in first }
    }

    static func viewKey(_ destination: SidebarDestination) -> String? {
        switch destination {
        case .allProjects: nil
        case let .project(projectID): "project-\(projectID.rawValue.uuidString)"
        case .favorites: "favorites"
        case .recent: "recent"
        case .agents, .history: nil
        }
    }

    /// Sizes of tiles and views the workspace no longer has; a live tile keeps its size in every view.
    /// The legacy mirror is pruned with the same rule, so both keys stay bounded; counted once.
    /// `projects` nil: the project list is not knowledge, so only tiles are pruned and no view goes.
    @discardableResult
    static func retain(
        sessions: Set<SessionID>, projects: Set<ProjectID>?, defaults: UserDefaults = .cockpit,
    ) -> Int {
        guard let data = defaults.data(forKey: key),
              let stored = try? JSONDecoder().decode([String: [PersistedSessionTileLayout]].self, from: data)
        else { return retainLegacy(sessions: sessions, projects: projects, defaults: defaults) }
        _ = retainLegacy(sessions: sessions, projects: projects, defaults: defaults)
        var kept = stored.mapValues { tiles in tiles.filter { sessions.contains($0.sessionID) } }
        if let projects {
            for view in kept.keys where !viewIsLive(view, projects: projects) {
                kept[view] = nil
            }
        }
        let dropped = stored.values.reduce(0) { $0 + $1.count } - kept.values.reduce(0) { $0 + $1.count }
        guard dropped > 0 else { return 0 }
        save(
            Dictionary(uniqueKeysWithValues: kept.map { view, tiles in
                (view, Dictionary(tiles.map { ($0.sessionID.rawValue, SessionTileLayoutPreference($0)) }) { first, _ in
                    first
                })
            }),
            defaults,
        )
        return dropped
    }

    private static func retainLegacy(
        sessions: Set<SessionID>, projects: Set<ProjectID>?, defaults: UserDefaults,
    ) -> Int {
        guard let data = defaults.data(forKey: legacyKey),
              let stored = try? JSONDecoder().decode([String: LegacyTiles].self, from: data)
        else { return 0 }
        var kept = stored.mapValues { tiles in
            tiles.filter { identifier, _ in
                guard let uuid = UUID(uuidString: identifier) else { return false }
                return sessions.contains(SessionID(rawValue: uuid))
            }
        }
        if let projects {
            for view in kept.keys where !viewIsLive(view, projects: projects) {
                kept[view] = nil
            }
        }
        let dropped = stored.values.reduce(0) { $0 + $1.count } - kept.values.reduce(0) { $0 + $1.count }
        guard dropped > 0, let encoded = try? JSONEncoder().encode(kept) else { return 0 }
        defaults.set(encoded, forKey: legacyKey)
        return dropped
    }

    /// `favorites` and `recent` belong to no project; a project view goes with its project.
    private static func viewIsLive(_ view: String, projects: Set<ProjectID>) -> Bool {
        guard view.hasPrefix("project-") else { return true }
        return UUID(uuidString: String(view.dropFirst("project-".count)))
            .map { projects.contains(ProjectID(rawValue: $0)) } ?? false
    }
}

extension CockpitRootView {
    /// The tile sizes of the visible view: the session grid keeps its own, every project its own.
    var visibleTileLayouts: [UUID: SessionTileLayoutPreference] {
        guard let key = CockpitViewTileLayouts.viewKey(destination) else { return sessionTileLayouts }
        return viewTileLayouts[key] ?? [:]
    }

    func setTileLayouts(_ layouts: [UUID: SessionTileLayoutPreference]) {
        guard let key = CockpitViewTileLayouts.viewKey(destination) else {
            sessionTileLayouts.merge(layouts) { _, new in new }
            persistWindowLayout()
            return
        }
        viewTileLayouts[key, default: [:]].merge(layouts) { _, new in new }
        CockpitViewTileLayouts.save(viewTileLayouts)
    }
}
