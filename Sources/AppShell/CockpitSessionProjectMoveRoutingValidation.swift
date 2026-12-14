import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

struct CockpitSessionProjectMoveRoutingSnapshot: Equatable {
    let link: WorkerLink?
    let globals: [String: OrchestratorWorker]
    let authority: CockpitSessionNoteAuthority?
    let launch: NativeInstructionReceipt?

    @MainActor var assignmentSHA256: String? {
        get throws {
            if let link {
                return try CockpitSessionProjectMoveAssignment.digest(link)
            }
            if let global = globals.first {
                return CockpitSessionProjectMoveAssignment.digest(
                    global.value,
                    delegation: global.key,
                )
            }
            return nil
        }
    }
}

extension CockpitRootView {
    func loadSessionProjectMoveRouting(_ session: SessionID) async throws {
        try await CockpitSessionProjectMoveControl.loadProjection()
        let linked = CockpitWorkerLinks.shared.links[session]?.handoff?.intentID
        let global = CockpitOrchestratorWorkers.all().values.filter { $0.tile == session.rawValue }
            .compactMap { $0.handoff?.intentID }
        for intent in Set(global + [linked].compactMap(\.self)) {
            _ = try await NativeInstructionJournal.shared.lookup(intent)
        }
    }

    func sessionProjectMoveRoutingSnapshot(
        _ request: SessionProjectMoveControlRequest,
    ) throws -> CockpitSessionProjectMoveRoutingSnapshot {
        let id = request.move.source.sessionID
        guard let session = workspaceSessions.first(where: { $0.id == id }) else {
            throw SessionProjectMoveError.sourceChanged
        }
        let links = CockpitWorkerLinks.shared
        let link = links.links[id]
        let globals = CockpitOrchestratorWorkers.all().filter { $0.value.tile == id.rawValue }
        guard globals.count <= 1, link == nil || globals.isEmpty else { throw SessionProjectMoveError.routingOwned }
        let moves = try CockpitSessionProjectMoveControl.requireEvidence().receipts
            .filter { $0.request.id != request.id }
        let chain = try SessionProjectMoveChain(current: request.move.source, receipts: moves)
        let snapshot = try projectMoveAssignmentSnapshot(
            session,
            request: request,
            link: link,
            globals: globals,
            moves: moves,
        )
        if let launch = snapshot.launch {
            try CockpitScopeStopLatch.shared.requireAllowed(session: nil, project: launch.target.projectID)
        }
        if let delegation = link?.delegationID ?? globals.first?.key {
            try CockpitSessionProjectMoveControl.requireEvidence().requireNoPendingReport(delegation: delegation)
        }
        if let launch = snapshot.launch, let digest = try snapshot.assignmentSHA256 {
            try CockpitSessionProjectMoveAssignment.require(chain.receipts, launch: launch, digest: digest)
        } else if chain.receipts.contains(where: { $0.sourceLaunchReceiptID != nil }) {
            throw SessionProjectMoveError.routingOwned
        }
        return snapshot
    }

    private func projectMoveAssignmentSnapshot(
        _ session: WorkspaceSession, request: SessionProjectMoveControlRequest, link: WorkerLink?,
        globals: [String: OrchestratorWorker], moves: [SessionProjectMoveReceipt],
    ) throws -> CockpitSessionProjectMoveRoutingSnapshot {
        var authority: CockpitSessionNoteAuthority?
        var launch: NativeInstructionReceipt?
        if let link {
            guard !link.reported, link.accepted != true, let intent = link.handoff?.intentID,
                  let receipt = NativeInstructionJournal.shared.records[intent]?.receipt,
                  let parent = workspaceSessions.first(where: { $0.id == link.parent }) else {
                throw SessionProjectMoveError.routingOwned
            }
            authority = try .init(
                source: parent,
                target: session,
                link: link,
                receipt: receipt,
                showedEarlier: { Self.tileShowed(parent.id, accountID: $0, threadID: $1) },
                projectMoves: moves,
            )
            launch = receipt
        } else if let global = globals.first {
            guard let intent = global.value.handoff?.intentID,
                  let receipt = NativeInstructionJournal.shared.records[intent]?.receipt else {
                throw SessionProjectMoveError.routingOwned
            }
            try CockpitSessionProjectMoveGlobalOrigin.require(
                global.value, delegation: global.key, current: request.move.source, launch: receipt, moves: moves,
            )
            launch = receipt
        } else {
            guard !NativeInstructionJournal.shared.records.values.contains(where: {
                $0.receipt.target.sessionID == session.id && $0.receipt.observedThreadID == session.threadID
                    && $0.receipt.launchPlan != nil && $0.receipt.launchState == .bound
                    && [.accepted, .resultSubmitted, .verified].contains($0.receipt.phase)
            }) else { throw SessionProjectMoveError.routingOwned }
        }
        return .init(link: link, globals: globals, authority: authority, launch: launch)
    }
}
