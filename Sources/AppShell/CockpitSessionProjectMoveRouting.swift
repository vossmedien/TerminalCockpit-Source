import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

@MainActor
enum CockpitSessionProjectMoveRouting {
    static func binding(_ session: WorkspaceSession) throws -> SessionProjectMoveBinding {
        guard let thread = session.threadID, !thread.isEmpty else {
            throw SessionProjectMoveError.routingOwned
        }
        return .init(
            sessionID: session.id, projectID: session.projectID, historyAccountID: session.effectiveHistoryAccountID,
            threadID: thread, workingDirectory: session.path,
            runtime: .init(
                provider: RuntimeProviderCatalog.provider(of: session.accountID, deepSeekAccountIDs: []),
                accountID: session.accountID,
                model: session.model,
                reasoningEffort: session.reasoning.isEmpty ? nil : session.reasoning,
            ),
            permissions: session.permissions, memory: session.memory,
        )
    }

    static func launchedBinding(
        _ session: WorkspaceSession, receipt: NativeInstructionReceipt,
        moves: [SessionProjectMoveReceipt]? = nil,
        assignmentSHA256: String? = nil,
    ) throws -> SessionProjectMoveBinding {
        let current = try binding(session)
        let evidence = try moves ?? CockpitSessionProjectMoveControl.requireEvidence().receipts
        guard !evidence.contains(where: {
            $0.request.move.source.sessionID == current.sessionID && $0.request.move.source.threadID == current.threadID
                && [.moving, .unknown].contains($0.phase)
        }) else { throw SessionProjectMoveError.routingOwned }
        guard let plan = receipt.launchPlan, receipt.target.sessionID == current.sessionID,
              receipt.target.accountID == current.historyAccountID,
              receipt.observedThreadID == current.threadID else { throw SessionProjectMoveError.routingOwned }
        if receipt.target.projectID == current.projectID, plan.workingDirectory == current.workingDirectory,
           !evidence.contains(where: { $0.request.move.source.sessionID == current.sessionID
                   && $0.request.move.source.threadID == current.threadID && $0.phase == .moved
           }) {
            return current
        }
        let chain = try SessionProjectMoveChain(
            current: current, receipts: evidence,
        )
        guard !chain.receipts.isEmpty, chain.receipts.allSatisfy({ $0.proof?.goalCreatedAt != nil }),
              receipt.goalObservation.map({ $0.createdAt == chain.receipts.first?.proof?.goalCreatedAt }) ?? true
        else { throw SessionProjectMoveError.routingOwned }
        guard let assignmentSHA256 else { throw SessionProjectMoveError.routingOwned }
        try CockpitSessionProjectMoveAssignment.require(chain.receipts, launch: receipt, digest: assignmentSHA256)
        return try chain.binding(projectID: receipt.target.projectID, workingDirectory: plan.workingDirectory)
    }

    static func sameTarget(
        current: CockpitSessionNoteAuthority, original: CockpitSessionNoteAuthority,
        moves: [SessionProjectMoveReceipt]? = nil,
    ) -> Bool {
        guard let evidence = try? moves ?? CockpitSessionProjectMoveControl.requireEvidence().receipts else {
            return false
        }
        guard !evidence.contains(where: {
            $0.request.move.source.sessionID == current.target.sessionID && [.moving, .unknown].contains($0.phase)
        }) else { return false }
        if current.target == original.target {
            return true
        }
        guard current.target.sessionID == original.target.sessionID,
              current.target.accountID == original.target.accountID,
              current.target.threadID == original.target.threadID,
              let thread = current.target.threadID else { return false }
        let binding = authorityBinding(current, thread: thread)
        do {
            let chain = try SessionProjectMoveChain(
                current: binding, receipts: evidence,
            )
            let before = try chain.binding(projectID: original.target.projectID, workingDirectory: original.target.path)
            return before.hasSameNativeLocation(as: authorityBinding(original, thread: thread))
                && chain.receipts.allSatisfy { $0.proof?.goalCreatedAt != nil }
        } catch { return false }
    }

    static func requireCaptured(
        _ authority: CockpitSessionNoteAuthority, launch: NativeInstructionReceipt,
        moves: [SessionProjectMoveReceipt]? = nil,
    ) throws {
        guard let plan = launch.launchPlan, let thread = authority.target.threadID else {
            throw SessionProjectMoveError.routingOwned
        }
        let receipts = try moves ?? CockpitSessionProjectMoveControl.requireEvidence().receipts
        let matching = receipts.filter {
            $0.request.move.source.sessionID == authority.target.sessionID && $0.request.move.source.threadID == thread
                && [.moving, .moved, .unknown].contains($0.phase)
        }
        if matching.isEmpty, authority.target.projectID == launch.target.projectID,
           authority.target.path == plan.workingDirectory {
            return
        }
        guard let latest = matching.filter({ $0.phase == .moved }).max(by: {
            ($0.completionOrdinal ?? 0) < ($1.completionOrdinal ?? 0)
        }) else { throw SessionProjectMoveError.routingOwned }
        let chain = try SessionProjectMoveChain(current: latest.request.move.targetBinding, receipts: matching)
        let capturedLocation = try chain.binding(
            projectID: authority.target.projectID,
            workingDirectory: authority.target.path,
        )
        guard capturedLocation.hasSameNativeLocation(as: authorityBinding(authority, thread: thread)),
              chain.receipts.allSatisfy({ $0.proof?.goalCreatedAt != nil }),
              launch.goalObservation.map({ $0.createdAt == chain.receipts.first?.proof?.goalCreatedAt }) ?? true
        else { throw SessionProjectMoveError.routingOwned }
        _ = try chain.binding(projectID: launch.target.projectID, workingDirectory: plan.workingDirectory)
        try CockpitSessionProjectMoveAssignment.require(
            chain.receipts,
            launch: launch,
            digest: CockpitSessionProjectMoveAssignment.digest(
                authority,
                launch: launch,
            ),
        )
    }

    private static func authorityBinding(
        _ authority: CockpitSessionNoteAuthority,
        thread: String,
    ) -> SessionProjectMoveBinding {
        .init(
            sessionID: authority.target.sessionID, projectID: authority.target.projectID,
            historyAccountID: authority.targetHistory, threadID: thread, workingDirectory: authority.target.path,
            runtime: .init(
                provider: .init(rawValue: authority.launchPlan.providerIdentifier),
                accountID: authority.target.accountID,
                model: authority.targetModel.model,
                reasoningEffort: authority.targetModel.reasoningEffort,
            ),
            permissions: authority.targetPermissions, memory: authority.targetMemory,
        )
    }
}
