import CoreDomain
import Foundation
import MacIntegration

/// The worker of an external delegation as it started: its branch name is then proven instead of
/// derived from its folder (13:12:22, 18.11.2026: "link-loser Worker", TC#125). It has no parent and
/// grants no end report, stop scope or close; a writing one holds its `ownedFiles` as writer claim (TC#303).
/// The receipt keeps its one acceptor (TC#64). `CockpitWorkerLinks.externalLinks` keeps it apart.
struct ExternalWorkerLink: Codable, Equatable {
    let delegationID: String
    let branch: String?
    /// The worker's own worktree; nil when it works in a folder without a branch of its own.
    let worktree: String?
    var projectID: ProjectID?
    let startedAt: Date
    /// The delegator's placement wish; kept across runtime switches and app restarts (TC#205).
    var placement: DelegationPlacement?
    /// Owned files declared by this external/board-started writing worker; nil for legacy or read-only links.
    var ownedFiles: [String]?
    /// True for read-only external passes (`board-intake`, explicitly read-only briefs) that hold no file lock.
    var readOnly: Bool?

    /// From the record the worker's start bound for its tile; nil for another tile's record.
    static func started(
        _ worker: SessionID, delegation: String, project: ProjectID?, records: [String: OrchestratorWorker],
        ownedFiles: [String]? = nil, readOnly: Bool = false, now: Date = Date(),
    ) -> ExternalWorkerLink? {
        guard let record = records[delegation], record.tile == worker.rawValue else { return nil }
        return .init(
            delegationID: delegation, branch: record.branch, worktree: record.branch == nil ? nil : record.worktree,
            projectID: project, startedAt: record.startedAt ?? now, placement: record.placement,
            ownedFiles: readOnly ? nil : ownedFiles, readOnly: readOnly ? true : nil,
        )
    }

    /// Branch and start a removed-worktree check may rely on: a link's or this one's, else only the
    /// branch name derived from the folder, which proves nothing.
    static func provenBranch(
        link: WorkerLink?, external: ExternalWorkerLink?, derived: String?,
    ) -> (branch: String?, proven: Bool, startedAt: Date?) {
        if let branch = link?.branch ?? external?.branch {
            return (branch, true, link?.startedAt ?? external?.startedAt)
        }
        return (derived, false, link?.startedAt ?? external?.startedAt)
    }

    /// The links in the app's state file (`CockpitStateStore`), in `defaults` only without one (tests).
    /// A file that exists but cannot be read or decoded is not writable: it is never replaced by an empty one.
    static func load(
        key: String, store: CockpitStateStore?, defaults: UserDefaults,
    ) -> (links: [String: ExternalWorkerLink], writable: Bool) {
        let decode = { (data: Data) in try? JSONDecoder().decode([String: ExternalWorkerLink].self, from: data) }
        guard let store else { return (defaults.data(forKey: key).flatMap(decode) ?? [:], true) }
        switch store.read(key) {
        case .missing: return ([:], true)
        case .unreadable: return ([:], false)
        case let .data(data): return decode(data).map { ($0, true) } ?? ([:], false)
        }
    }

    static func save(
        _ links: [String: ExternalWorkerLink], key: String, store: CockpitStateStore?, defaults: UserDefaults,
    ) {
        guard let data = try? CockpitWorkerLinksStorage.encoder.encode(links) else { return }
        if let store {
            _ = store.write(data, for: key)
        } else {
            defaults.set(data, forKey: key)
        }
    }
}
