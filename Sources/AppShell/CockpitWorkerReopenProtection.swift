import CoreDomain
import Foundation

/// A manual reopen keeps precisely the old worker report open, including across app restarts.
/// Only IDs and report timestamps are stored, never instructions, paths or native goal state.
@MainActor
final class CockpitWorkerReopenProtection {
    static let shared = CockpitWorkerReopenProtection()
    static let key = "cockpit.sessions.worker-reopen-protection"

    private struct ReportEpisode: Codable, Equatable {
        let parent: UUID
        let delegationID: String
        let startedAt: Date
        let reportedAt: Date

        init?(link: WorkerLink?) {
            guard let link, link.reported else { return nil }
            parent = link.parent.rawValue
            delegationID = link.delegationID
            startedAt = link.startedAt
            reportedAt = link.reportedAt ?? link.startedAt
        }
    }

    private let defaults: UserDefaults
    private var episodes: [String: ReportEpisode]

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        episodes = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([String: ReportEpisode].self, from: $0) } ?? [:]
    }

    /// Call only for an explicit manual reopen, never automatic restoration.
    func rememberReopen(id: SessionID, link: WorkerLink?) {
        let episode = ReportEpisode(link: link)
        guard episodes[id.rawValue.uuidString] != episode else { return }
        episodes[id.rawValue.uuidString] = episode
        save()
    }

    /// Only a changed report ends the old reopen intent. A later turn does not make an old report new.
    func isProtected(id: SessionID, link: WorkerLink?) -> Bool {
        let identifier = id.rawValue.uuidString
        guard let remembered = episodes[identifier] else { return false }
        guard ReportEpisode(link: link) == remembered else {
            episodes[identifier] = nil
            save()
            return false
        }
        return true
    }

    /// Keep at most one protection per extant, unchanged worker report.
    func retain(links: [SessionID: WorkerLink]) {
        let retained = episodes.filter { identifier, episode in
            guard let uuid = UUID(uuidString: identifier) else { return false }
            return ReportEpisode(link: links[SessionID(rawValue: uuid)]) == episode
        }
        guard retained != episodes else { return }
        episodes = retained
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(episodes) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
