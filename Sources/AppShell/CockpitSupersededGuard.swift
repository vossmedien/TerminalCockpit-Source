import CockpitInboxFeature
import CoreDomain
import Foundation

/// TC#244 (224-B): one predicate for every automatic and manual relaunch. A delegation its lead replaced
/// (`supersededBy`, TC#243) is never continued again: not by the limit pass, a limited goal's resume, an account
/// or provider switch, a goal resume, `reopen` or a bulk resume. BetterIPTV, 04.12.2026: `f39e23ee`, replaced by
/// `e6e6815e` the day before, ran on after an account switch next to its successor. The lock hangs on the
/// delegation, never on an account or a session ID alone (lead's decision 4): a tile's link names its
/// delegation first, else the receipt that names the tile; a tile its link binds to another delegation is free.
@MainActor
final class CockpitSupersededGuard {
    struct Entry: Equatable, Sendable {
        let delegationID: String
        let successor: String

        /// The refusal every path gives, so the lead sees the same reason wherever a relaunch stopped.
        var reason: String {
            "SUPERSEDED: Auftrag \(delegationID) ist ersetzt durch \(successor); kein Wiederanlauf setzt ihn fort."
        }
    }

    struct Index: Equatable, Sendable {
        var successors: [String: String] = [:]
        var sessions: [SessionID: String] = [:]

        init(receipts: [ExternalDelegationReceipt] = []) {
            for receipt in receipts {
                guard let successor = receipt.supersededBy else { continue }
                successors[receipt.id] = successor
                if let session = receipt.sessionID.flatMap(UUID.init(uuidString:)) {
                    sessions[SessionID(rawValue: session)] = receipt.id
                }
            }
        }

        func entry(for session: SessionID, link: WorkerLink?) -> Entry? {
            let delegation = link?.delegationID ?? sessions[session]
            guard let delegation, let successor = successors[delegation] else { return nil }
            return .init(delegationID: delegation, successor: successor)
        }
    }

    static let shared = CockpitSupersededGuard()

    /// One notice per replaced delegation episode, even if a runtime switch gives its work a new tile ID.
    static func episodeID(for entry: Entry) -> String {
        "superseded-\(entry.delegationID)-\(entry.successor)".lowercased()
    }

    /// Replaced from the receipts by `refresh`; a test sets it directly.
    var index = Index()
    /// Tile and successor pairs whose lead heard of a refused relaunch in this run; the note's own ID keeps a
    /// restart from writing it twice (`noteExists`).
    var notified: Set<String> = []

    /// The delegation that replaced the one this tile works for; nil for every tile nobody replaced.
    func entry(for session: SessionID, links: [SessionID: WorkerLink]? = nil) -> Entry? {
        if let link = (links ?? CockpitWorkerLinks.shared.links)[session] {
            return index.entry(for: session, link: link)
        }
        if links == nil, let external = CockpitWorkerLinks.shared.externalLinks[session],
           let successor = index.successors[external.delegationID] {
            return .init(delegationID: external.delegationID, successor: successor)
        }
        return index.entry(for: session, link: nil)
    }

    func requireNotSuperseded(_ session: SessionID) throws {
        if let entry = entry(for: session) {
            throw NativeControlError(entry.reason)
        }
    }

    /// Reads the receipts off the main thread (cached listing, `recentReceipts`) before a pass or a request
    /// decides. An unreadable folder keeps the last index: a lock once seen is never lifted by a failed read.
    func refresh(inbox: DelegationInbox = .standard) async {
        let receipts = await Task.detached(priority: .utility) {
            inbox.recentReceipts(limit: .max).filter(\.isSuperseded)
        }.value
        let fresh = Index(receipts: receipts)
        index.successors.merge(fresh.successors) { _, new in new }
        index.sessions.merge(fresh.sessions) { _, new in new }
    }

    /// The switch pass's requests, read after the index so a switch never moves a replaced delegation.
    func pendingRuntimeSwitchRequests(in inbox: DelegationInbox) async -> [RuntimeSwitchRequest] {
        await refresh(inbox: inbox)
        return await Task.detached(priority: .utility) { inbox.pendingRuntimeSwitchRequests() }.value
    }
}

extension CockpitRootView {
    /// The limit pass's whole subject list; the superseded lock is read fresh before it decides (TC#244).
    func limitSwitchSubjects() -> (
        subjects: [WorkspaceSession], unsettled: Set<SessionID>, reserveHeld: Set<SessionID>,
    ) {
        limitSwitchSubjects(in: bulkRuntimeSessions)
    }

    /// A relaunch that stopped at a replaced delegation tells the lead once, with the reason (TC#244).
    func supersededRefusal(_ session: WorkspaceSession) -> CockpitSupersededGuard.Entry? {
        guard let entry = CockpitSupersededGuard.shared.entry(for: session.id) else { return nil }
        notifyOwnerOfSupersededRelaunch(session, entry: entry)
        return entry
    }

    /// The same refusal as an error for a request path (`reopen`, goal resume, switch, bulk resume).
    func requireNotSuperseded(_ session: WorkspaceSession) throws {
        if let entry = supersededRefusal(session) {
            throw NativeControlError(entry.reason)
        }
    }

    /// The tiles of a switch request minus replaced ones; a named tile that is replaced refuses the request.
    func supersededSwitchScope(_ ids: [SessionID], named: Bool) throws -> [SessionID] {
        try ids.filter { id in
            guard let session = allWorkspaceSessions.first(where: { $0.id == id }),
                  let entry = supersededRefusal(session) else { return true }
            if named {
                throw NativeControlError(entry.reason)
            }
            return false
        }
    }
}
