import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitSessionReopenControl {
    /// The tile that asks, or nil for the operator (an admitted external request or the app). The gate
    /// decides first (`CockpitControlGate`); a tile asks only through its own native binding, and that
    /// binding names the tile the gate admitted (F7).
    static func source(
        _ request: SessionReopenRequest, sessions: [WorkspaceSession],
    ) throws -> WorkspaceSession? {
        let admitted = try CockpitControlGate.admit(request)
        guard let caller = request.caller else {
            guard admitted.tile == nil else {
                throw NativeControlError("SOURCE_UNAUTHORIZED: a tile reopens only through its native caller binding.")
            }
            return nil
        }
        guard caller.isManaged, request.repairDirectory == nil,
              admitted.tile.map({ $0.rawValue.uuidString.lowercased() == caller.sessionID }) ?? true,
              request.resumeGoalCreatedAt == nil || request.ownerHandback != nil,
              let source = sessions.first(where: {
                  $0.id.rawValue.uuidString.lowercased() == caller.sessionID
                      && $0.accountID.rawValue.uuidString.lowercased() == caller.accountID
                      && $0.threadID == caller.threadID && $0.path == caller.cwd
              }) else { throw NativeControlError("SOURCE_UNAUTHORIZED: native caller binding changed.") }
        return source
    }

    static func authorizePair(
        source: WorkspaceSession, target: WorkspaceSession, delegationID: String?,
        links: [SessionID: WorkerLink], ownerAuthority: String? = nil, receipt: (String) -> NativeInstructionReceipt?,
        showedEarlier: (SessionID, AccountID, String) -> Bool = { _, _, _ in false },
    ) throws {
        if source.id == target.id {
            return
        }
        guard let delegationID else {
            throw NativeControlError("SOURCE_UNAUTHORIZED: a verified direct delegation is required.")
        }
        let parent: WorkspaceSession
        let worker: WorkspaceSession
        if links[target.id]?.parent == source.id {
            parent = source; worker = target
        } else if links[source.id]?.parent == target.id {
            parent = target; worker = source
        } else {
            throw NativeControlError("SOURCE_UNAUTHORIZED: unrelated session.")
        }
        guard let link = links[worker.id], link.delegationID == delegationID,
              let handoff = receipt("worker-handoff:" + delegationID) else {
            throw NativeControlError("SOURCE_UNAUTHORIZED: delegation receipt unavailable.")
        }
        // The authority below needs a confirmed launch too; an unacknowledged brief gets its own reason
        // instead of SOURCE_UNAVAILABLE (TC#99). The receipt stays the only source of that confirmation.
        guard [.accepted, .resultSubmitted, .verified].contains(handoff.phase),
              handoff.nativeTurnID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw NativeControlError(
                "LAUNCH_UNCONFIRMED: the worker never acknowledged delegation \(delegationID) "
                    + "(launch \(handoff.phase.rawValue)); its lead cannot reopen or release it. "
                    + "The user continues the tile in the app.",
            )
        }
        let authority = try CockpitSessionNoteAuthority(
            source: parent, target: worker, link: link, receipt: handoff,
            showedEarlier: { showedEarlier(parent.id, $0, $1) },
        )
        if let ownerAuthority, try authority.identity() != ownerAuthority {
            throw NativeControlError("OWNER_HANDBACK_AUTHORITY_CHANGED")
        }
    }
}

extension CockpitRootView {
    /// Runs before every effect of a reopen or resume, so the gate decides each time (in `source`): a
    /// setting revoked while the restore ran stops the next step.
    func authorizeSessionReopen(_ request: SessionReopenRequest, target: WorkspaceSession) throws {
        try requireNotSuperseded(target) // TC#244: no reopen or resume continues a replaced delegation
        try requireBulkGoalResumeAuthorization(request)
        guard let source = try CockpitSessionReopenControl.source(request, sessions: allWorkspaceSessions) else {
            return
        }
        // Explicit target latch release grants no right to release a different source's STOP.
        if source.id != target.id {
            try CockpitScopeStopLatch.shared.requireAllowed(session: source.id, project: source.projectID)
            try CockpitAccountWorkReserve.shared.requireWork(source.accountID)
        }
        if let handback = request.ownerHandback {
            _ = try request.bindingOwnerHandback(handback)
            guard CockpitWorkerLinks.shared.links[target.id]?.parent == source.id,
                  !CockpitManualGoalPauses.holds(source),
                  target.effectiveHistoryAccountID == handback.historyAccountID else {
                throw NativeControlError("OWNER_HANDBACK_SOURCE_CHANGED")
            }
        }
        try CockpitSessionReopenControl.authorizePair(
            source: source, target: target, delegationID: request.delegationID,
            links: CockpitWorkerLinks.shared.links, ownerAuthority: request.ownerHandback?.authority,
            receipt: { intent in
                let loaded = CockpitSessionReopenControl.launchReceipts[request.id]
                return NativeInstructionJournal.shared.records[intent]?.receipt
                    ?? (loaded?.intentID == intent ? loaded : nil)
            },
            showedEarlier: { Self.tileShowed($0, accountID: $1, threadID: $2) },
        )
    }

    /// The bounded journal projection drops older launch receipts; a reopen of an older worker
    /// reads its delegation's launch once from SQL so every synchronous fence of this request sees it.
    func loadSessionReopenLaunch(_ request: SessionReopenRequest) async {
        await CockpitSupersededGuard.shared.refresh()
        guard request.caller != nil, let delegation = request.delegationID else { return }
        CockpitSessionReopenControl.launchReceipts[request.id] =
            try? await NativeInstructionJournal.shared.lookup("worker-handoff:" + delegation)?.receipt
    }
}
