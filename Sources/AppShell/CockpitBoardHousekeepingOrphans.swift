import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation

extension CockpitBoardHousekeeping {
    static func isOrphanedBinding(
        _ item: BoardItem, fact: BoardWorkerFact, receipt: ExternalDelegationReceipt?,
        tileOpen: Bool, hasPendingLaunch: Bool = false, now: Date = Date(),
    ) -> Bool {
        BoardWorkerLoss.isOrphanedBinding(
            item, fact: fact, receiptUpdatedAt: receipt?.updatedAt,
            tileOpen: tileOpen, hasPendingLaunch: hasPendingLaunch, now: now,
        )
    }

    static func unboundInProgressCandidates(
        _ items: [BoardItem], starting: [BoardIssueReference], inFlight: Set<BoardIssueReference>,
        decidedTickets: Set<Int> = [], now: Date = Date(),
    ) -> [BoardItem] {
        BoardWorkerLoss.unboundInProgressCandidates(
            items, starting: starting, inFlight: inFlight, decidedTickets: decidedTickets, now: now,
        )
    }
}

/// TC#393: since when the board slot sees a bound worker's tile resting under its own stop, by session. Kept in
/// memory and counted from the slot's own sight: after a restart or a lifted project stop the `idleGrace` begins
/// anew, so no worker loses its ticket for a stop that was no decision about it.
@MainActor
enum CockpitBoardStoppedWorkers {
    static var since: [SessionID: Date] = [:]

    /// Records or clears the tile's stop as seen at `now`; returns since when it stands.
    static func observe(_ session: SessionID, stopped: Bool, now: Date) -> Date? {
        guard stopped else {
            since[session] = nil
            return nil
        }
        let seen = since[session] ?? now
        since[session] = seen
        return seen
    }

    /// Forgets every tile no ticket in "In Arbeit" is bound to (lowercased session IDs).
    static func keep(_ bound: Set<String>) {
        since = since.filter { bound.contains($0.key.rawValue.uuidString.lowercased()) }
    }
}

extension CockpitRootView {
    func releaseLostBoardWorkers(
        items: [BoardItem], facts: [String: BoardWorkerFact], workflow: BoardWorkflow, now: Date = Date(),
    ) async {
        // A lead's start on the same ticket not bound yet (a `continues` waiting for its worker) takes the
        // ticket over itself; releasing it meanwhile would ask the lead to start what already starts.
        let starting = CockpitBoardLeadBindings.shared.book.entries.filter { $0.boundAt == nil }.map(\.reference)
        let bound = CockpitBoardHousekeeping.releaseCandidates(items, starting: starting)
        let open = Set(openSessions().map { $0.id.rawValue.uuidString.lowercased() })
        CockpitBoardStoppedWorkers.keep(Set(bound.compactMap { $0.binding?.sessionID.lowercased() }))
        let pendingLaunches = Set(NativeInstructionJournal.shared.records.values.compactMap { record in
            record.receipt.phase == .waiting ? FirstBriefHolds.delegationID(record) : nil
        })
        // Two tickets can carry the same delegation in their board field (projectx #923/#927, 10.12.):
        // read each receipt once, as `CockpitBoardSlotHolders.facts` does, instead of trapping on the key.
        let boundIDs = Set(bound.compactMap { $0.binding?.delegationID })
        let receipts = await Task.detached(priority: .utility) {
            Dictionary(uniqueKeysWithValues: boundIDs.map { id in
                (id, DelegationInbox.standard.externalReceipt(id: id))
            })
        }.value
        var released = 0
        for item in bound where released < CockpitBoardHousekeeping.itemsPerPass {
            let didRelease = await releaseLostBoundWorker(
                item, facts: facts, receipts: receipts, open: open,
                pendingLaunches: pendingLaunches, workflow: workflow, now: now,
            )
            if didRelease {
                released += 1
            }
        }
        await releaseUnboundBoardWorkers(
            items: items, starting: starting, workflow: workflow, releasedCount: released, now: now,
        )
    }

    private func releaseLostBoundWorker(
        _ item: BoardItem, facts: [String: BoardWorkerFact], receipts: [String: ExternalDelegationReceipt?],
        open: Set<String>, pendingLaunches: Set<String>, workflow: BoardWorkflow, now: Date,
    ) async -> Bool {
        guard let binding = item.binding, let fact = facts[binding.delegationID] else { return false }
        // TC#282: after a successful report the lead's decision frees the ticket once the tile is closed.
        let tileOpen = open.contains(binding.sessionID.lowercased())
        var verdict: BoardLeadVerdict?
        if case .reported(.success, _) = fact, !tileOpen {
            verdict = await CockpitBoardSlotHolders.verdict(on: binding.delegationID, inbox: .standard)
        }
        let receipt = receipts[binding.delegationID] ?? nil
        let pending = pendingLaunches.contains(binding.delegationID)
        let orphaned = CockpitBoardHousekeeping.isOrphanedBinding(
            item, fact: fact, receipt: receipt, tileOpen: tileOpen, hasPendingLaunch: pending, now: now,
        )
        // TC#393/TC#421: nobody works on the ticket for `idleGrace` (accepted and left, or the worker stopped).
        let idle = BoardWorkerLoss.IdleWorker(
            fact: fact, verdict: verdict, tileOpen: tileOpen, stoppedSince: boardWorkerStoppedSince(binding, now: now),
            receiptUpdatedAt: receipt?.updatedAt, hasPendingLaunch: pending,
        )
        guard let reason = BoardWorkerLoss.reason(fact, verdict: verdict, tileOpen: tileOpen, orphaned: orphaned)
            ?? BoardWorkerLoss.idleReason(item, worker: idle, now: now) else { return false }
        do {
            guard try await workflow.releaseLostWorker(
                item.reference, binding: binding, reason: reason, keepBinding: verdict != nil,
            ) != nil else { return false }
            if verdict == nil {
                CockpitBoardLeadBindings.shared.update { $0.release(binding.delegationID) }
            }
        } catch {
            CockpitOrchestrationLog.logger
                .error("board release failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        CockpitBoardIdleReleases.note(at: now)
        let text = BoardWorkerLoss.leadText(item.reference, delegationID: binding.delegationID, reason: reason)
        await reportBoardEvent(repository: item.reference.repository, text: text)
        return true
    }

    /// TC#393: since when the bound worker's tile is seen resting under its own confirmed stop without a process
    /// (`restsStopped`: the user's STOP, a lead's or an inactivity stop of that session). Nil while it runs or may
    /// run, under a project or global stop (they pause a whole scope and release no ticket) and when the worker
    /// moved to another tile.
    func boardWorkerStoppedSince(_ binding: BoardWorkBinding, now: Date) -> Date? {
        guard let session = workspaceSessions.first(where: {
            $0.id.rawValue.uuidString.caseInsensitiveCompare(binding.sessionID) == .orderedSame
        }) else { return nil }
        let latch = CockpitScopeStopLatch.shared
        let linked = CockpitWorkerLinks.shared.worker(for: binding.delegationID)
        let stopped = restsStopped(session, latch: latch) && !latch.isStopped(project: session.projectID)
            && !CockpitGlobalStopPolicy.shared.isStopped && (linked == nil || linked == session.id)
        return CockpitBoardStoppedWorkers.observe(session.id, stopped: stopped, now: now)
    }

    func releaseUnboundBoardWorkers(
        items: [BoardItem], starting: [BoardIssueReference], workflow: BoardWorkflow, releasedCount: Int,
        now: Date = Date(),
    ) async {
        let decided = await Task.detached(priority: .utility) {
            CockpitBoardLeadDecisions.decidedTickets(CockpitBoardLeadDecisions.receipts(in: .standard))
        }.value
        let unbound = CockpitBoardHousekeeping.unboundInProgressCandidates(
            items, starting: starting, inFlight: CockpitBoardStart.inFlight, decidedTickets: decided, now: now,
        )
        var released = releasedCount
        for item in unbound where released < CockpitBoardHousekeeping.itemsPerPass {
            released += 1
            do {
                guard try await workflow.releaseUnboundInProgress(item.reference) != nil else { continue }
                CockpitBoardIdleReleases.note(at: now)
            } catch {
                CockpitOrchestrationLog.logger
                    .error("board unbound release failed: \(error.localizedDescription, privacy: .public)")
                continue
            }
            let text = BoardWorkerLoss.leadText(
                item.reference, delegationID: "ohne-bindung", reason: "keine gebundene Worker-Session",
            )
            await reportBoardEvent(repository: item.reference.repository, text: text)
        }
    }
}

/// TC#421: when the board released a ticket from "In Arbeit" nobody worked on, for the hourly report's count. Kept
/// in memory for one day; a restart starts the count anew (the report then counts from the restart).
@MainActor
enum CockpitBoardIdleReleases {
    private static var times: [Date] = []

    static func note(at date: Date, count: Int = 1) {
        times = times.filter { date.timeIntervalSince($0) < 86400 } + Array(repeating: date, count: max(0, count))
    }

    static func count(since date: Date) -> Int {
        times.count { $0 >= date }
    }

    /// Tests only.
    static func reset() {
        times = []
    }
}
