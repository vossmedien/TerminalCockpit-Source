import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation
import ReleaseChannelFeature

/// Explicit manual-open history. Process activity, restores and transfers never update it.
@MainActor
@Observable
final class CockpitRecentWorkspace {
    enum Target: Hashable, Codable {
        case project(ProjectID)
        case session(SessionID)

        var storageID: String {
            switch self {
            case let .project(id): "project:\(id.rawValue.uuidString)"
            case let .session(id): "session:\(id.rawValue.uuidString)"
            }
        }
    }

    struct Entry: Identifiable, Equatable, Codable {
        let target: Target
        let lastOpenedAt: Date
        /// Initial updatedAt is a fallback, never evidence of a manual opening.
        let isInitialFallback: Bool
        var id: Target {
            target
        }
    }

    private struct Stored: Codable {
        let entries: [Entry]
        let hasSeededBaseline: Bool
    }

    static let storageKey = "cockpit.workspace.recent-opened"
    static let maximumRows = 12
    private(set) var entries: [Entry]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var hasSeededBaseline: Bool

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        let stored = defaults.data(forKey: Self.storageKey).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        entries = Self.bounded(stored?.entries ?? [])
        hasSeededBaseline = stored?.hasSeededBaseline ?? false
    }

    /// Call only after the user's requested opening actually succeeds, including a stopped session.
    func recordManualOpen(_ target: Target, at date: Date = .now) {
        guard date.timeIntervalSinceReferenceDate.isFinite else { return }
        entries = Self.bounded(
            entries.filter { $0.target != target }
                + [Entry(target: target, lastOpenedAt: date, isInitialFallback: false)],
        )
        persist()
    }

    /// Root calls with the loaded workspace. An empty transient load does not consume the baseline.
    /// Existing fallback rows follow their chat's native activity; manual opens keep their own date.
    func seedInitialBaseline(sessions: [WorkspaceSession]) {
        guard !sessions.isEmpty else { return }
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        var changed = false
        entries = entries.map { entry in
            guard entry.isInitialFallback, case let .session(id) = entry.target,
                  let session = byID[id], session.displayedActivityAt != entry.lastOpenedAt else { return entry }
            changed = true
            return Entry(target: entry.target, lastOpenedAt: session.displayedActivityAt, isInitialFallback: true)
        }
        if !hasSeededBaseline {
            let existing = Set(entries.map(\.target))
            let baseline = sessions.filter { !existing.contains(.session($0.id)) }.map {
                Entry(target: .session($0.id), lastOpenedAt: $0.displayedActivityAt, isInitialFallback: true)
            }
            entries = Self.bounded(entries + baseline)
            hasSeededBaseline = true
            changed = true
        }
        if changed {
            persist()
        }
    }

    /// Clears only the manual-open history. Sessions and tiles stay untouched.
    /// The seeded baseline stays consumed so the next start does not re-add every session.
    func reset() {
        entries = []
        hasSeededBaseline = true
        persist()
    }

    func entry(for target: Target) -> Entry? {
        entries.first { $0.target == target }
    }

    private func persist() {
        let stored = Stored(entries: entries, hasSeededBaseline: hasSeededBaseline)
        guard let data = try? JSONEncoder().encode(stored) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    private static func bounded(_ entries: [Entry]) -> [Entry] {
        let sorted = entries.filter(\.lastOpenedAt.timeIntervalSinceReferenceDate.isFinite).sorted {
            if $0.isInitialFallback != $1.isInitialFallback {
                return !$0.isInitialFallback
            }
            if $0.lastOpenedAt != $1.lastOpenedAt {
                return $0.lastOpenedAt > $1.lastOpenedAt
            }
            return $0.target.storageID < $1.target.storageID
        }
        var seen = Set<Target>()
        return Array(sorted.filter { seen.insert($0.target).inserted }.prefix(maximumRows))
    }
}
