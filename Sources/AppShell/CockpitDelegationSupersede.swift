import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation

/// TC#243 (224-A): before a lead's worker is placed, the delegation it replaces ends. BetterIPTV, 03.12.2026: the
/// lead replaced `f39e23ee` by `e6e6815e`; `f39e23ee` stayed open and, after the account switch of 04.12., ran
/// on at the living-room TV. Replaced means only `continues <alt>`, or the same board ticket of the same lead,
/// and never inside a shared plan: parallel packages stay untouched, and work without ticket and `continues` is
/// never guessed. The lock hangs on the delegation (its receipt), not on an account or a session ID.
enum CockpitDelegationSupersede {
    struct Predecessor: Equatable {
        let id: String
        let reason: String
    }

    /// The receipts worth reading: the continued delegation and the other holders of this one's ticket.
    static func candidateIDs(
        of delegation: String, continues: String?, reservations: BoardLeadReservations,
    ) -> Set<String> {
        var ids: Set<String> = continues.map { [$0] } ?? []
        if let mine = reservations.entries.last(where: { $0.delegationID == delegation }), let lead = mine.lead {
            let leadKey = lead.lowercased()
            ids.formUnion(reservations.entries.filter {
                $0.lead?.lowercased() == leadKey && BoardLeadReservations.same($0.reference, mine.reference)
            }.map(\.delegationID))
        }
        ids.remove(delegation)
        return ids
    }

    /// The earlier delegations `delegation` replaces, `continues` first. Only ones with a receipt `replaces`
    /// admits; whether one is really replaced decides its receipt under the report writer lock (`end`).
    /// A delegation already replaced itself replaces nothing, and on the same ticket only an earlier admitted
    /// one that does not continue this one counts: a late start of an old order never ends its successor.
    static func predecessors(
        of delegation: String, continues: String?, receipts: [String: ExternalDelegationReceipt],
        reservations: BoardLeadReservations, unstartedOnly: Bool = false,
    ) -> [Predecessor] {
        guard receipts[delegation]?.isSuperseded != true else { return [] }
        let open = { (id: String) in
            guard id != delegation, let receipt = receipts[id] else { return false }
            return replaces(receipt, successor: receipts[delegation], unstartedOnly: unstartedOnly)
        }
        var found: [Predecessor] = []
        if let continues, open(continues) {
            found.append(.init(id: continues, reason: "continues \(continues)"))
        }
        if !unstartedOnly, let mineIndex = reservations.entries.lastIndex(where: { $0.delegationID == delegation }),
           reservations.entries[mineIndex].lead != nil {
            let mine = reservations.entries[mineIndex]
            let same = candidateIDs(of: delegation, continues: nil, reservations: reservations)
            for id in same.sorted() where id != continues && open(id) {
                guard let theirIndex = reservations.entries.lastIndex(where: { $0.delegationID == id }) else {
                    continue
                }
                let theirs = reservations.entries[theirIndex]
                let earlier = theirs.admittedAt < mine.admittedAt
                    || (theirs.admittedAt == mine.admittedAt && theirIndex < mineIndex)
                guard earlier, theirs.continuing != delegation else { continue }
                found.append(.init(id: id, reason: "gleiches Ticket \(mine.reference.text)"))
            }
        }
        return found
    }

    /// Whether `successor` may replace `receipt`: it has no original report, shares no plan with it and, where
    /// both name one, has the same requesting lead. `unstartedOnly` (#348, at the successor's acceptance) takes
    /// only the same lead's own `received` or `approved` order, never one without a known lead. #363: the
    /// acceptance path asks this again under the report writer lock (`DelegationInbox.supersedeUnstarted`).
    static func replaces(
        _ receipt: ExternalDelegationReceipt, successor: ExternalDelegationReceipt?, unstartedOnly: Bool,
    ) -> Bool {
        guard successor?.isSuperseded != true else { return false }
        let plan = successor?.planID
        let lead = successor?.requesterSessionID?.lowercased()
        let finished = receipt.report.map { !$0.isStopEndReport } == true
        let otherLead = lead != nil && receipt.requesterSessionID.map { $0.lowercased() != lead } == true
        let unstarted = !unstartedOnly || [.received, .approved].contains(receipt.state)
            && lead != nil && receipt.requesterSessionID?.lowercased() == lead
        return !finished && !otherLead && unstarted && (plan == nil || receipt.planID != plan)
    }

    /// Ends `predecessor` for `delegation` in its receipt, off the main actor. At acceptance (`unstartedOnly`)
    /// the decision is read and written under one lock (#363); at placement `supersede` checks the receipt's
    /// end under the lock itself and a started predecessor is replaced.
    static func end(
        _ predecessor: Predecessor, by delegation: String, unstartedOnly: Bool, inbox: DelegationInbox,
    ) -> ExternalDelegationReceipt? {
        guard unstartedOnly else {
            return inbox.supersede(id: predecessor.id, by: delegation, reason: predecessor.reason)
        }
        return inbox.supersedeUnstarted(id: predecessor.id, by: delegation, reason: predecessor.reason) {
            replaces($0, successor: $1, unstartedOnly: true)
        }
    }

    /// A predecessor another delegation already replaced: its worktree belongs to that successor, so a third
    /// one does not take it over. Nil for the successor itself and for one nobody replaced.
    static func heldBySuccessor(_ receipt: ExternalDelegationReceipt, placing delegation: String) -> String? {
        guard let successor = receipt.supersededBy, successor != delegation else { return nil }
        return "dem Nachfolger \(successor)"
    }
}

extension CockpitRootView {
    /// Ends the delegations `delegation` replaces before it is placed: receipt and abort report first (they
    /// make the end durable), then each one's tile stops through the confirmed session stop with its restart
    /// lock, so no relaunch continues it. The worktree stays: the successor may work on there. The requesting
    /// lead is never stopped. Returns the superseded delegation IDs.
    @discardableResult
    func supersedePredecessors(
        of delegation: String, continues: String?, parent: SessionID?, inbox: DelegationInbox = .standard,
        unstartedOnly: Bool = false,
    ) async -> [String] {
        let bindings = CockpitBoardLeadBindings.shared
        await bindings.load()
        let reservations = bindings.book
        let ids = CockpitDelegationSupersede.candidateIDs(
            of: delegation, continues: continues, reservations: reservations,
        )
        guard !ids.isEmpty else { return [] }
        let receipts = await Task.detached(priority: .utility) {
            (ids.union([delegation])).reduce(into: [String: ExternalDelegationReceipt]()) { found, id in
                found[id] = inbox.externalReceipt(id: id)
            }
        }.value
        var superseded: [String] = []
        for predecessor in CockpitDelegationSupersede.predecessors(
            of: delegation, continues: continues, receipts: receipts, reservations: reservations,
            unstartedOnly: unstartedOnly,
        ) {
            let id = predecessor.id
            guard let receipt = await Task.detached(priority: .utility, operation: {
                CockpitDelegationSupersede.end(predecessor, by: delegation, unstartedOnly: unstartedOnly, inbox: inbox)
            }).value else { continue }
            CockpitWorkerPlacements.retire(id)
            bindings.update { $0.release(id) }
            // IDs only: the reason may name a repository.
            CockpitOrchestrationLog.logger.notice(
                "delegation \(id, privacy: .public) superseded by \(delegation, privacy: .public)",
            )
            await stopSupersededTiles(of: receipt, parent: parent)
            superseded.append(id)
        }
        return superseded
    }

    /// Whether `request` goes on to planning; one that passes the dependency check first ends the unstarted
    /// predecessor it `continues` (#348), so a request refused for its plan replaces nothing.
    func plansAfterContinues(_ request: DelegationRequest, inbox: DelegationInbox) async -> Bool {
        guard !refusesUnboundDependencyPlan(request) else { return false }
        await supersedeUnstartedPredecessors(of: request, inbox: inbox)
        return true
    }

    /// #348: a successor that `continues` a delegation which has not started (`received`, `approved`) replaces it
    /// when the successor is accepted, not only when it is placed: the successor may wait for a long time (files,
    /// plan), and the predecessor would start as its duplicate meanwhile. Same rules as at placement (same lead,
    /// no shared plan); a started predecessor stays for the placement, which stops its tile.
    func supersedeUnstartedPredecessors(of request: DelegationRequest, inbox: DelegationInbox = .standard) async {
        guard request.continues != nil, request.sessionID != nil, request.externalAgentID == nil else { return }
        let parent = request.sessionID.flatMap(UUID.init(uuidString:)).map(SessionID.init(rawValue:))
        await supersedePredecessors(
            of: request.id, continues: request.continues, parent: parent, inbox: inbox, unstartedOnly: true,
        )
    }

    /// The tiles of a replaced delegation: its links and the session its receipt names, unless a link binds
    /// that tile to another delegation. Each stops under its restart lock, running or not, also an archived one.
    private func stopSupersededTiles(of receipt: ExternalDelegationReceipt, parent: SessionID?) async {
        let links = CockpitWorkerLinks.shared.links
        var tiles = Set(links.filter { $0.value.delegationID == receipt.id }.keys)
        if let named = receipt.sessionID.flatMap(UUID.init(uuidString:)).map(SessionID.init(rawValue:)),
           links[named].map({ $0.delegationID == receipt.id }) ?? true {
            tiles.insert(named)
        }
        if let parent {
            tiles.remove(parent)
        }
        let known = Set(allWorkspaceSessions.map(\.id))
        for tile in tiles where known.contains(tile) {
            let report = await executeScopeStop(.session(tile, includesWorkers: false), origin: .control)
            if report?.failures.isEmpty != true {
                CockpitOrchestrationLog.logger.error(
                    "delegation \(receipt.id, privacy: .public) superseded, but its tile stop was not confirmed",
                )
            }
        }
    }
}
