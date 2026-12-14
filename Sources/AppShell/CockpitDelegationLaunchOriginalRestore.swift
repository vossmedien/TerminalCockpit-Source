import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature
import SessionFeature

extension CockpitRootView {
    func prepareDelegationLaunchOriginalRestore(
        _ pending: DelegationLaunchReconciliationReceipt, launch: NativeInstructionReceipt,
        original: ExternalDelegationReceipt, proof: OrchestrationExistingLaunchProof,
        permit: CockpitGlobalStopPermit, inbox: DelegationInbox,
    ) async throws -> OrchestrationExistingLaunchProof {
        let operation = try await originalLaunchRestoreOperation(
            pending, launch: launch, original: original, proof: proof, permit: permit, inbox: inbox,
        )
        let store = operation.store; let request = operation.request; let digest = operation.bindingDigest
        try await Task.detached(priority: .utility) {
            try store.claimOriginalRestore(request, launch: launch, bindingDigest: digest)
        }.value
        try await requireOriginalLaunchRestore(operation)
        guard let restored = try await orchestrationConnector?.restoreExistingWorkerLaunch(
            proof: proof, context: operation.context,
            authorize: { try await requireOriginalLaunchRestore(operation) },
        ) else {
            throw NativeControlError(
                "LAUNCH_ORIGINAL_RESTORE_UNPROVEN: Runtime-/Originalkonfigurationsbeleg nicht bestätigt; "
                    + "Originalcaller/Projektlead muss denselben Restore abgleichen, kein Ersatzstart.",
            )
        }
        try await requireOriginalLaunchRestore(operation)
        if let reason = restored.unresolvedReason(for: launch) {
            throw NativeControlError(reason)
        }
        let frontendProof = restored.validating { try await requireOriginalLaunchRestore(operation) }
        try await prepareOriginalLaunchFrontend(operation, proof: frontendProof)
        try await requireOriginalLaunchRestore(operation)
        // Only the following bind may advance this receipt; frontend launch kept the exact original SQL guard.
        return restored.validating { try await requireOriginalLaunchRestore(operation, allowOriginalBinding: true) }
    }

    private func originalLaunchRestoreOperation(
        _ pending: DelegationLaunchReconciliationReceipt, launch: NativeInstructionReceipt,
        original: ExternalDelegationReceipt, proof: OrchestrationExistingLaunchProof,
        permit: CockpitGlobalStopPermit, inbox: DelegationInbox,
    ) async throws -> CockpitDelegationLaunchRestoreOperation {
        let request = pending.request
        try requireDelegationReconcile(request, original: original, launch: launch, permit: permit, in: inbox)
        guard let lease = try await orchestrationConnector?.existingRetainedGoalLease(
            accountID: proof.accountID, sessionID: proof.sessionID,
            historyAccountID: proof.historyAccountID, threadID: proof.threadID,
        ), lease.runtimeIdentifier == proof.runtimeIdentifier, lease.accountID == proof.accountID,
        lease.sessionID == proof.sessionID, lease.historyAccountID == proof.historyAccountID,
        lease.threadID == proof.threadID else {
            throw NativeControlError("LAUNCH_ORIGINAL_GOAL_UNPROVEN: Keine Originalgoal-Leselease.")
        }
        try requireDelegationReconcile(request, original: original, launch: launch, permit: permit, in: inbox)
        guard let goal = try await lease.readGoal() else {
            throw NativeControlError("LAUNCH_ORIGINAL_GOAL_MISSING: Originalgoal fehlt.")
        }
        if let reason = CockpitDelegationLaunchReconciliation.originalGoalHold(goal, expected: goal, launch: launch) {
            throw NativeControlError(reason)
        }
        try requireDelegationReconcile(request, original: original, launch: launch, permit: permit, in: inbox)
        let context = try await originalLaunchRestoreContext(launch, proof: proof)
        try requireDelegationReconcile(request, original: original, launch: launch, permit: permit, in: inbox)
        try await proof.validateBinding()
        try requireDelegationReconcile(request, original: original, launch: launch, permit: permit, in: inbox)
        return try .init(
            request: request, original: original, launch: launch, proof: proof, permit: permit, inbox: inbox,
            store: .init(inbox: inbox), goalLease: lease, goal: goal, context: context,
            bindingDigest: Self.originalLaunchRestoreDigest(launch, proof: proof, goal: goal, context: context),
        )
    }

    private func originalLaunchRestoreContext(
        _ launch: NativeInstructionReceipt, proof: OrchestrationExistingLaunchProof,
    ) async throws -> OrchestrationSessionContext {
        guard let plan = launch.launchPlan, let commands = sessionCommands else { throw SessionInputNotReady() }
        // Same producer as the original worker launch (memory.disabled); no requested blob is proof by itself.
        let configuration = try await commands.nativeRemoteSessionConfiguration(
            accountID: proof.accountID, threadID: proof.threadID, memory: .disabled,
        )
        return .init(
            identity: .init(
                accountID: proof.accountID, projectID: launch.target.projectID, sessionID: proof.sessionID,
                threadID: proof.threadID, runtimeIdentifier: proof.runtimeIdentifier,
            ), title: "Worker", workingDirectory: URL(fileURLWithPath: plan.workingDirectory),
            model: .init(model: plan.model, reasoningEffort: plan.reasoningEffort), permissions: plan.permissions,
            backendConfiguration: configuration,
        )
    }

    private static func originalLaunchRestoreDigest(
        _ launch: NativeInstructionReceipt, proof: OrchestrationExistingLaunchProof,
        goal: CodexThreadGoalSnapshot, context: OrchestrationSessionContext,
    ) throws -> String {
        let fields = [
            launch.receiptID.uuidString, String(launch.revision), launch.payloadDigest,
            launch.launchPlan?.contractDigest ?? "", proof.accountID.rawValue.uuidString,
            proof.historyAccountID.rawValue.uuidString, proof.sessionID.rawValue.uuidString,
            proof.runtimeIdentifier, String(proof.processID), String(proof.processStartedAt.timeIntervalSince1970),
            proof.threadID, proof.workingDirectory, String(goal.createdAt ?? 0),
            nativeInstructionPayloadDigest(payloadIdentity: "worker-goal/v1", text: goal.objective),
            goal.tokenBudget.map(String.init) ?? "nil",
            nativeInstructionPayloadDigest(
                payloadIdentity: "worker-original-configuration/v1",
                text: context.backendConfiguration?.base64EncodedString() ?? "",
            ),
        ]
        return try nativeInstructionPayloadDigest(
            payloadIdentity: "worker-original-restore/v1", text: JSONEncoder().encode(fields).base64EncodedString(),
        )
    }

    private func prepareOriginalLaunchFrontend(
        _ operation: CockpitDelegationLaunchRestoreOperation, proof: OrchestrationExistingLaunchProof,
    ) async throws {
        try await proof.validateBinding()
        guard let connection = try await orchestrationConnector?.existingTerminalConnection(
            accountID: proof.accountID, sessionID: proof.sessionID, historyAccountID: proof.historyAccountID,
        ), connection.preservesSessionOnDetach, connection.runtimeIdentifier == proof.runtimeIdentifier,
        let commands = sessionCommands else { throw NativeControlError("LAUNCH_ORIGINAL_BACKEND_UNAVAILABLE") }
        try await proof.validateBinding()
        if runtimeStore.runtime(for: proof.sessionID)?.lifecycle.isRunning == true {
            return
        }
        let session = try originalLaunchDescriptor(operation)
        let launch = try await commands.remoteLaunch(.init(
            session: .init(
                threadID: proof.threadID,
                name: session.session,
                workingDirectory: operation.context.workingDirectory,
                model: proof.model,
            ),
            accountID: proof.accountID,
            configuration: .init(
                model: proof.model,
                reasoning: proof.reasoningEffort,
                permissions: operation.context.permissions,
                memory: .disabled,
            ),
            arguments: connection.arguments, environment: connection.environment,
        ))
        try await proof.validateBinding()
        try await installOriginalLaunchFrontend(
            session.replacing(with: launch),
            launch: launch,
            operation: operation,
            proof: proof,
        )
    }

    private func originalLaunchDescriptor(_ operation: CockpitDelegationLaunchRestoreOperation) throws
        -> WorkspaceSession {
        let target = operation.launch.target
        if let session = workspaceSessions.first(where: { $0.id == target.sessionID }) {
            return session
        }
        guard let plan = operation.launch.launchPlan,
              let project = projectController.projects.first(where: { $0.id == target.projectID }) else {
            throw NativeControlError("LAUNCH_ORIGINAL_PROJECT_UNAVAILABLE")
        }
        return .init(
            id: target.sessionID, threadID: operation.proof.threadID, projectID: target.projectID,
            accountID: target.accountID, historyAccountID: operation.proof.historyAccountID,
            project: project.name, session: "Worker", account: "Codex", model: plan.model,
            reasoning: plan.reasoningEffort, permissions: plan.permissions,
            path: plan.workingDirectory, activity: .ready, transcript: [],
        )
    }

    private func installOriginalLaunchFrontend(
        _ session: WorkspaceSession, launch: CodexSessionLaunch,
        operation: CockpitDelegationLaunchRestoreOperation, proof: OrchestrationExistingLaunchProof,
    ) async throws {
        let runtime = try originalLaunchRuntime(session)
        let generation = runtime.lifecycle.userInputGeneration
        let replacement = WorkspaceSessionReplacementReceipt()
        let check: @MainActor (WorkspaceSession) -> Bool = { candidate in
            (try? requireOriginalLaunchRestoreControls(operation)) != nil
                && Self.plannedWorkerMatches(operation.launch, session: candidate)
                && candidate.threadID == proof.threadID && runtimeStore.runtime(for: candidate.id) === runtime
                && runtime.lifecycle.userInputGeneration == generation
                && !runtime.lifecycle.isRunning && runtime.lifecycle.processIdentifier == nil
                && ClaudeInputBox.draft(in: runtime.lifecycle.liveInputScreenText) == nil
        }
        guard check(session) else { throw NativeControlError("LAUNCH_ORIGINAL_FRONTEND_HELD") }
        // A planned worker restored after a restart is a start of its own: same effect check.
        try await requireStartSpendingAllowed(
            projectID: session.projectID, provider: WorkerProvider.codex.rawValue, model: session.model,
            effort: session.reasoning, account: session.accountID,
            delegation: "launch:\(session.id.rawValue.uuidString)",
        )
        try await runtime.replaceDescriptor(
            session, configuration: launch.plan.configuration, stillWanted: check, replacementReceipt: replacement,
            authorizeLaunch: { try await proof.validateBinding() },
        )
        try await proof.validateBinding()
        let running = try runningSessionReopen(session)
        guard replacement.confirmsOwnedLaunch(pid: running.0, birth: running.1),
              replacement.confirmsOwnedInstructions(session) else {
            throw NativeControlError("LAUNCH_ORIGINAL_FRONTEND_UNCONFIRMED")
        }
        if workspaceSessions.contains(where: { $0.id == session.id }) {
            replaceWorkspaceSession(session)
        } else {
            workspaceSessions.append(session); workspaceTiles.addVisible(session)
        }
        guard await persistSessionsAndTiles() else { throw SessionCommandUIError.persistenceUnavailable }
        try await proof.validateBinding()
        guard try runningSessionReopen(session) == running else { throw NativeControlError("LAUNCH_FRONTEND_CHANGED") }
    }

    private func originalLaunchRuntime(_ session: WorkspaceSession) throws -> WorkspaceSessionRuntime {
        if workspaceSessions.contains(where: { $0.id == session.id }) {
            guard windowRegistry.claim(session.id, for: currentWindowID),
                  let runtime = runtimeStore.runtime(for: session.id) ?? runtimeStore.materialize(session)
            else { throw SessionCommandUIError.sessionOwnedByAnotherWindow }
            return runtime
        }
        try claimReservedWorkerID(session.id)
        guard let runtime = runtimeStore.add(session) else { throw SessionCommandUIError.runtimeUnavailable }
        return runtime
    }
}
