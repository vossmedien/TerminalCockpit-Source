import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// Central decisions retain their existing action permission; external reports grant none.
    func prepareAutoParkAction(
        _ decision: OrchestrationDecision, context: OrchestrationSessionContext,
        authorize: @escaping @MainActor @Sendable () async throws -> Void,
        check: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        do {
            try await prepareAuthorizedAutoParkAction(decision, context: context, authorize: authorize, check: check)
        } catch let admission as CockpitExternalNoteAdmission {
            switch admission {
            case let .waiting(reason), let .rejected(reason): throw NativeControlError(reason)
            }
        } catch CockpitScopeStopError.scopeStopped {
            throw NativeControlError("AUTO_PARK_SCOPE_STOPPED: Die Session oder ihr Projekt ist gestoppt.")
        }
    }

    private func prepareAuthorizedAutoParkAction(
        _ decision: OrchestrationDecision, context: OrchestrationSessionContext,
        authorize: @escaping @MainActor @Sendable () async throws -> Void,
        check: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        try check()
        guard let target = workspaceSessions.first(where: { $0.id == decision.target.sessionID }) else {
            throw CockpitExternalNoteAdmission.rejected(
                "AUTO_PARK_ACTION_TARGET_UNAVAILABLE: Die ursprüngliche Zielsession fehlt.",
            )
        }
        guard let proof = CockpitScopeStopLatch.shared.autoPark(for: target.id),
              [.parking, .parked, .restoring].contains(proof.phase) else {
            try CockpitScopeStopLatch.shared.requireAllowed(session: target.id, project: target.projectID)
            return
        }
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try requireAutoParkActionContext(proof, target: target, decision: decision, context: context, permit: permit)
        guard decision.actionKind != .peerInformation else {
            throw CockpitExternalNoteAdmission.rejected(
                "AUTO_PARK_CURRENT_ACTION_AUTHORITY_REQUIRED: Eine Peerinformation erteilt keine Action-Freigabe.",
            )
        }
        guard proof.phase == .parked, proof.owner == nil else {
            throw CockpitExternalNoteAdmission.waiting(
                "AUTO_PARK_RESTORE_EFFECT_UNCONFIRMED: Der frühere Wiederherstellungsversuch ist noch ungeklärt.",
            )
        }
        let owner = CockpitAutoParkProof.Owner(
            requestID: "orchestration-action:" + decision.actionID.uuidString,
            payloadDigest: Self.nativeInstructionPayloadDigest(
                payloadIdentity: "auto-park-action/v1/" + decision.taskID.rawValue.uuidString,
                text: decision.proposal,
            ),
        )
        try await performAutoParkRestore(proof, owner: owner, target: target, authorize: { current in
            try await authorize()
            try await requireAutoParkActionGoal(current, target: target, decision: decision)
            try await authorize()
        }, check: { current in
            try check()
            try requireAutoParkActionContext(
                current, target: target, decision: decision, context: context, permit: permit,
            )
        })
        // The Controller rechecks the old action after this callback. Its original target is immutable.
    }

    private func requireAutoParkActionContext(
        _ proof: CockpitAutoParkProof, target: WorkspaceSession,
        decision: OrchestrationDecision, context: OrchestrationSessionContext, permit: CockpitGlobalStopPermit,
    ) throws {
        try Task.checkCancellation()
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        try requireAutoParkTarget(proof, target: target)
        guard let controller = orchestration, controller.currentContext(forSession: target.id) == context,
              context.identity == decision.target,
              context.identity.accountID == target.accountID, context.identity.projectID == target.projectID,
              context.identity.threadID == target.threadID,
              context.workingDirectory == URL(fileURLWithPath: target.path),
              !target.isClaudeSession, context.permissions == target.permissions,
              context.model?.model == target.model, context.model?.reasoningEffort == target.reasoning,
              context.model?.effectiveProvider != .claudeCode,
              let task = controller.state.tasks.first(where: { $0.id == decision.taskID && !$0.isArchived }),
              task.responsibleSession == context.identity, task.source.kind == .nativeGoal,
              let goal = proof.goal, task.source.nativeGoalCreatedAt == goal.createdAt else {
            throw CockpitExternalNoteAdmission.rejected(
                "AUTO_PARK_ACTION_ORIGINAL_BINDING_CHANGED: Session, Account, Thread, CWD oder Goal wurden geändert.",
            )
        }
        guard CockpitAccountWorkReserve.shared.blocked[target.accountID] == nil else {
            throw CockpitExternalNoteAdmission
                .waiting("AUTO_PARK_ACCOUNT_RESERVE_HELD: Die Kontoreserve hält Arbeit an.")
        }
        try CockpitAccountWorkReserve.shared.requireWork(target.accountID)
    }

    private func requireAutoParkActionGoal(
        _ proof: CockpitAutoParkProof, target: WorkspaceSession, decision: OrchestrationDecision,
    ) async throws {
        let goal = try await readAutoParkGoal(target)
        if goal?.state == .paused {
            throw CockpitExternalNoteAdmission
                .rejected("AUTO_PARK_ACTION_NATIVE_GOAL_PAUSED: Das Goal ist nativ pausiert.")
        }
        if goal?.state == .budgetLimited {
            throw CockpitExternalNoteAdmission.rejected(
                "AUTO_PARK_ACTION_NATIVE_GOAL_BUDGET_LIMITED: Das native Goalbudget ist ausgeschöpft.",
            )
        }
        guard let expected = proof.goal, expected.matches(goal),
              orchestration?.state.tasks.first(where: { $0.id == decision.taskID })?.source.goal == goal?.objective
        else {
            throw CockpitExternalNoteAdmission.rejected(
                "AUTO_PARK_ACTION_NATIVE_GOAL_CHANGED: Das ursprüngliche native Goal ist nicht aktuell bestätigt.",
            )
        }
    }
}
