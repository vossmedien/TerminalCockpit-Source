import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

@MainActor
enum CockpitSessionProjectMoveWriterClaims {
    static func preserving(
        in project: ProjectID, openTiles: Set<SessionID>,
        currentSessions: [WorkspaceSession], links: [SessionID: WorkerLink],
    ) -> [WorkerAdmission.Running] {
        let original = links
            .filter { openTiles.contains($0.key) && !$0.value.reported && $0.value.projectID == project }
            .map { WorkerAdmission.Running(
                delegationID: $0.value.delegationID,
                ownedFiles: $0.value.contract?.ownedFiles ?? [],
                parent: $0.value.parent,
            ) }
        do {
            let evidence = try CockpitSessionProjectMoveControl.requireEvidence()
            let projected = try projected(
                in: project, currentSessions: currentSessions, links: links, globals: CockpitOrchestratorWorkers.all(),
                moves: evidence.receipts,
                launches: NativeInstructionJournal.shared.records, reported: { evidence.reported[$0] },
            )
            return original + projected.filter { claim in !original.contains { $0.delegationID == claim.delegationID } }
        } catch {
            // Existing admission treats an empty boundary as a conflict, never as a project grant.
            return original + [WorkerAdmission.unconfirmedProjectMove]
        }
    }

    /// The original claim is kept by the caller. This adds claims only from receipts and an exact live descriptor.
    static func projected(
        in project: ProjectID, currentSessions: [WorkspaceSession], links: [SessionID: WorkerLink],
        globals: [String: OrchestratorWorker], moves: [SessionProjectMoveReceipt],
        launches: [String: NativeInstructionRecord],
        reported: (String) -> ExternalDelegationReceipt? = { _ in nil },
    ) throws -> [WorkerAdmission.Running] {
        let candidates = Set(moves.filter {
            [.moving, .moved, .unknown].contains($0.phase)
                && ($0.request.move.source.projectID == project || $0.request.move.destination.projectID == project)
        }.map(\.request.move.source.sessionID))
        var claims: [WorkerAdmission.Running] = []
        for id in candidates {
            let link = links[id]
            let global = globals.filter { $0.value.tile == id.rawValue }
            if link?.accepted == true {
                continue
            }
            if link == nil, global.isEmpty {
                guard try handedBack(id, moves: moves, reported: reported)
                else { throw SessionProjectMoveError.routingOwned }
                continue
            }
            guard global.count <= 1, link == nil || global.isEmpty,
                  let session = currentSessions.first(where: { $0.id == id })
            else { throw SessionProjectMoveError.routingOwned }
            let current = try CockpitSessionProjectMoveRouting.binding(session)
            let chain = try SessionProjectMoveChain(current: current, receipts: moves)
            guard !chain.receipts.isEmpty else { throw SessionProjectMoveError.routingOwned }
            try claims.append(claim(
                session,
                current: current,
                link: link,
                global: global.first,
                moves: moves,
                launches: launches,
                currentSessions: currentSessions,
            ))
        }
        return claims
    }

    private static func claim(
        _ session: WorkspaceSession, current: SessionProjectMoveBinding, link: WorkerLink?,
        global: Dictionary<String, OrchestratorWorker>.Element?, moves: [SessionProjectMoveReceipt],
        launches: [String: NativeInstructionRecord], currentSessions: [WorkspaceSession],
    ) throws -> WorkerAdmission.Running {
        if let link {
            guard let intent = link.handoff?.intentID, let launch = launches[intent]?.receipt,
                  let parent = currentSessions.first(where: { $0.id == link.parent }) else {
                throw SessionProjectMoveError.routingOwned
            }
            _ = try CockpitSessionNoteAuthority(
                source: parent, target: session, link: link, receipt: launch,
                showedEarlier: { CockpitRootView.tileShowed(parent.id, accountID: $0, threadID: $1) },
                projectMoves: moves,
            )
            return .init(
                delegationID: link.delegationID, ownedFiles: link.contract?.ownedFiles ?? [], parent: link.parent,
            )
        } else if let global {
            guard let intent = global.value.handoff?.intentID, let launch = launches[intent] else {
                throw SessionProjectMoveError.routingOwned
            }
            try CockpitSessionProjectMoveGlobalOrigin.require(
                global.value, delegation: global.key, current: current, launch: launch.receipt, moves: moves,
            )
            // A legacy global launch without bounded writes reserves the target exclusively.
            return .init(delegationID: global.key, ownedFiles: launch.workDraft?.writeBoundaries ?? [])
        }
        throw SessionProjectMoveError.routingOwned
    }

    private static func handedBack(
        _ session: SessionID, moves: [SessionProjectMoveReceipt], reported: (String) -> ExternalDelegationReceipt?,
    ) throws -> Bool {
        let related = moves.filter { $0.request.move.source.sessionID == session }
        guard let latest = related.filter({ $0.phase == .moved }).max(by: {
            ($0.completionOrdinal ?? 0) < ($1.completionOrdinal ?? 0)
        }) else { return false }
        let chain = try SessionProjectMoveChain(current: latest.request.move.targetBinding, receipts: related)
        guard let intent = latest.sourceHandoffIntentID, intent.hasPrefix("worker-handoff:"),
              chain.receipts.allSatisfy({ $0.sourceHandoffIntentID == intent
                      && $0.sourceLaunchReceiptID == latest.sourceLaunchReceiptID
                      && $0.sourceAssignmentSHA256 == latest.sourceAssignmentSHA256 }),
              let receipt = reported(String(intent.dropFirst("worker-handoff:".count))),
              receipt.state == .reported, receipt.report != nil,
              receipt.sessionID.flatMap(UUID.init(uuidString:)) == session.rawValue,
              receipt.threadID == chain.current.threadID,
              receipt.accountID.flatMap(UUID.init(uuidString:)) == chain.current.runtime.accountID.rawValue,
              receipt.projectID.flatMap(UUID.init(uuidString:)) == chain.origin.projectID.rawValue else { return false }
        // This releases the runtime claim only. Git/worktree ownership and Lead acceptance remain separate.
        return true
    }
}
