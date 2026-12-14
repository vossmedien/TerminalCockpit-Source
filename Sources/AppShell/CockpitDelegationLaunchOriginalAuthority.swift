import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

@MainActor
struct CockpitDelegationLaunchRestoreOperation {
    let request: DelegationLaunchReconciliationRequest
    let original: ExternalDelegationReceipt
    let launch: NativeInstructionReceipt
    let proof: OrchestrationExistingLaunchProof
    let permit: CockpitGlobalStopPermit
    let inbox: DelegationInbox
    let store: DelegationLaunchReconciliationInbox
    let goalLease: OrchestrationRetainedGoalLease
    let goal: CodexThreadGoalSnapshot
    let context: OrchestrationSessionContext
    let bindingDigest: String
}

extension CockpitDelegationLaunchReconciliation {
    /// A claim is a permanent NoBrief hold, including after a successful launch binding or restart.
    static func originalBriefHold(
        _ launch: NativeInstructionReceipt, inbox: DelegationInbox = .standard,
    ) async -> String? {
        do {
            let held = try await Task.detached(priority: .utility) {
                try DelegationLaunchReconciliationInbox(inbox: inbox).holdsOriginalBrief(launch)
            }.value
            return held ? "LAUNCH_RECONCILE_NO_BRIEF: Originalrestore-Claim hält den alten Initialbrief; "
                + "nur denselben Originaleffekt abgleichen, kein erneuter Versand." : nil
        } catch {
            return "LAUNCH_RECONCILE_CLAIM_UNREADABLE: Originalclaim nicht sicher lesbar; "
                + "Initialbrief bleibt gehalten. Owner: Originalcaller/Projektlead."
        }
    }

    static func originalGoalMatches(
        _ fresh: CodexThreadGoalSnapshot?, expected: CodexThreadGoalSnapshot, launch: NativeInstructionReceipt,
    ) -> Bool {
        originalGoalHold(fresh, expected: expected, launch: launch) == nil
    }

    static func originalGoalHold(
        _ fresh: CodexThreadGoalSnapshot?, expected: CodexThreadGoalSnapshot, launch: NativeInstructionReceipt,
    ) -> String? {
        guard let fresh else { return "LAUNCH_ORIGINAL_GOAL_MISSING: Originalgoal fehlt." }
        guard let created = expected.createdAt, fresh.createdAt == created else {
            return "LAUNCH_ORIGINAL_GOAL_IDENTITY_CHANGED: Native Erstellzeit fehlt oder weicht ab."
        }
        guard ![.paused, .budgetLimited, .complete].contains(fresh.state) else {
            return "LAUNCH_ORIGINAL_GOAL_PROTECTED: Native Goalstatus \(fresh.state.rawValue) bleibt geschützt."
        }
        guard fresh.objective == expected.objective,
              CockpitRootView.nativeInstructionPayloadDigest(payloadIdentity: "worker-goal/v1", text: fresh.objective)
              == launch.launchPlan?.requestedGoalDigest else {
            return "LAUNCH_ORIGINAL_GOAL_OBJECTIVE_CHANGED: Originalziel passt nicht zum Launchvertrag."
        }
        guard fresh.tokenBudget == expected.tokenBudget else {
            return "LAUNCH_ORIGINAL_GOAL_BUDGET_CHANGED: Originalbudget geändert."
        }
        guard launch.goalObservation.map({
            $0.createdAt == created && $0.objectiveDigest == launch.launchPlan?.requestedGoalDigest
        }) ?? true else { return "LAUNCH_ORIGINAL_GOAL_OBSERVATION_CHANGED: Frühere Goalbindung weicht ab." }
        return nil
    }

    static func matchesOriginalLaunchReceipt(
        _ current: NativeInstructionReceipt?, original: NativeInstructionReceipt,
        threadID: String, allowBinding: Bool,
    ) -> Bool {
        guard let current else { return false }
        if current == original {
            return true
        }
        guard allowBinding, original.phase == .waiting, original.launchState == .unknown,
              original.revision < Int.max, current.observedRuntimeRevision?.isEmpty == false else { return false }
        var bound = original
        bound.launchState = .bound; bound.observedThreadID = threadID
        bound.observedRuntimeRevision = current.observedRuntimeRevision
        bound.revision += 1; bound.updatedAt = current.updatedAt
        return current == bound
    }
}

extension CockpitRootView {
    func requireOriginalLaunchRestore(
        _ operation: CockpitDelegationLaunchRestoreOperation, allowOriginalBinding: Bool = false,
    ) async throws {
        try requireOriginalLaunchRestoreControls(operation)
        let current = try await NativeInstructionJournal.shared.lookup(operation.launch.intentID)
        try requireOriginalLaunchRestoreControls(operation)
        guard CockpitDelegationLaunchReconciliation.matchesOriginalLaunchReceipt(
            current?.receipt, original: operation.launch, threadID: operation.proof.threadID,
            allowBinding: allowOriginalBinding,
        ) else { throw NativeControlError("ORIGINAL_LAUNCH_CHANGED: SQL-Originalbindung nicht unverändert.") }
        let goal = try await operation.goalLease.readGoal()
        try requireOriginalLaunchRestoreControls(operation)
        if let reason = CockpitDelegationLaunchReconciliation.originalGoalHold(
            goal, expected: operation.goal, launch: operation.launch,
        ) {
            throw NativeControlError(reason)
        }
        let store = operation.store; let request = operation.request
        let launch = operation.launch; let digest = operation.bindingDigest
        try await Task.detached(priority: .utility) {
            try store.requireOriginalRestoreClaim(request, launch: launch, bindingDigest: digest)
        }.value
        try requireOriginalLaunchRestoreControls(operation)
    }

    func requireOriginalLaunchRestoreControls(_ operation: CockpitDelegationLaunchRestoreOperation) throws {
        try requireDelegationReconcile(
            operation.request, original: operation.original, launch: operation.launch,
            permit: operation.permit, in: operation.inbox,
        )
        let target = operation.launch.target
        let inputs = CockpitWorkerLinks.shared.inputs[target.sessionID] ?? []
        guard inputs.isEmpty || (inputs.count == 1
            && CockpitWorkerLinks.shared.firstInput(for: target.sessionID)?.nativeIntentID == operation.launch.intentID)
        else { throw NativeControlError("LAUNCH_ORIGINAL_INPUT_HELD: Andere Originaleingabe unverändert gehalten.") }
        guard !CockpitScopeStopCenter.shared.blocksRestore(session: target.sessionID, project: target.projectID)
        else { throw NativeControlError("LAUNCH_ORIGINAL_SCOPE_STOP: Originalstop hält den Restore.") }
        guard !questionCenter.blocksNativeInput(to: target.sessionID)
        else { throw NativeControlError("LAUNCH_ORIGINAL_QUESTION_PENDING: Offene Rückfrage hält den Restore.") }
        guard let project = projectController.projects.first(where: { $0.id == target.projectID }),
              projectController.isReachable(project)
        else { throw NativeControlError("LAUNCH_ORIGINAL_PROJECT_UNAVAILABLE: Originalprojekt nicht erreichbar.") }
        guard self.project(for: URL(fileURLWithPath: operation.proof.workingDirectory))?.id == target.projectID
        else { throw NativeControlError("LAUNCH_ORIGINAL_PROJECT_BINDING_CHANGED: Original-CWD anders zugeordnet.") }
        if let session = workspaceSessions.first(where: { $0.id == target.sessionID }) {
            guard Self.plannedWorkerMatches(operation.launch, session: session),
                  session.threadID == operation.proof.threadID,
                  session.effectiveHistoryAccountID == operation.proof.historyAccountID
            else { throw NativeControlError("LAUNCH_ORIGINAL_SESSION_BINDING_CHANGED: Originalsession geändert.") }
            guard !CockpitManualGoalPauses.holds(session)
            else { throw NativeControlError("LAUNCH_ORIGINAL_GOAL_PAUSED: Manueller Goal-Halt bleibt geschützt.") }
        }
    }
}
