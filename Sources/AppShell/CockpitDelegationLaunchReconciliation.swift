import CockpitInboxFeature
import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature
import TerminalSwiftTermAdapter

@MainActor
enum CockpitDelegationLaunchReconciliation {
    static var inFlight = Set<String>()

    static func matchesOriginal(
        _ request: DelegationLaunchReconciliationRequest, original: ExternalDelegationReceipt,
        launch: NativeInstructionReceipt,
    ) -> Bool {
        guard request.matchesOriginalCaller(original, launch: launch), original.report == nil,
              [.unknown, .started, .ended].contains(original.state), launch.intentID == request.intentID,
              launch.authorizationScope == "worker-handoff", launch.authorizationID == launch.intentID,
              let plan = launch.launchPlan, plan.contractDigest.count == 64,
              plan.contractDigest.allSatisfy({ "0123456789abcdef".contains($0) }),
              launch.target.engineIdentifier == "codex",
              plan.providerIdentifier != "claude",
              original.accountID.map({ UUID(uuidString: $0) == launch.target.accountID.rawValue }) ?? true,
              original.sessionID.map({ UUID(uuidString: $0) == launch.target.sessionID.rawValue }) ?? true,
              [.unknown, .bound].contains(launch.launchState), launch.phase == .waiting else { return false }
        return true
    }

    /// Compare endpoints in memory only; arguments may include native authentication flags.
    static func remoteEndpoint(_ arguments: [String]) -> String? {
        let indices = arguments.indices.filter {
            arguments[$0] == "--remote" || arguments[$0].hasPrefix("--remote=")
        }
        guard indices.count == 1, let index = indices.first else { return nil }
        if arguments[index] == "--remote" {
            return index + 1 < arguments.count ? arguments[index + 1] : nil
        }
        return String(arguments[index].dropFirst("--remote=".count))
    }
}

extension CockpitRootView {
    func runDelegationLaunchReconciliationCycle(inbox: DelegationInbox) async {
        guard isPrimaryWindow, didBootstrapWorkspace, !CockpitRunningSessionMemory.isTerminating else { return }
        let store = DelegationLaunchReconciliationInbox(inbox: inbox)
        do {
            let receipts = try await Task.detached(priority: .utility) { try store.receipts() }.value
            let pending = receipts.filter { [.queued, .checking].contains($0.phase) }.prefix(4)
            for receipt in pending {
                guard !CockpitDelegationLaunchReconciliation.inFlight.contains(receipt.request.id) else { continue }
                if receipt.request.isLegacyReportRecovery {
                    await reconcileAcceptedLegacyReport(receipt, inbox: inbox, store: store)
                } else if receipt.phase == .checking {
                    var interrupted = receipt; interrupted.phase = .unresolved
                    interrupted.detail = "LAUNCH_RECONCILE_INTERRUPTED: Start ungeklärt; kein neuer Start."
                    let result = interrupted
                    _ = try await Task.detached(priority: .utility) { try store.finish(result) }.value
                } else if receipt.phase == .queued {
                    await reconcileDelegationLaunch(receipt.request, inbox: inbox, store: store)
                }
            }
        } catch { CockpitOrchestrationLog.logger.error("delegation launch reconciliation receipt unavailable") }
    }

    private func reconcileDelegationLaunch(
        _ request: DelegationLaunchReconciliationRequest, inbox: DelegationInbox,
        store: DelegationLaunchReconciliationInbox,
    ) async {
        guard CockpitDelegationLaunchReconciliation.inFlight.insert(request.id).inserted else { return }
        defer { CockpitDelegationLaunchReconciliation.inFlight.remove(request.id) }
        do {
            var result = try await Task.detached(priority: .utility) { try store.claim(request) }.value
            do {
                result = try await observeDelegationLaunch(result, inbox: inbox)
            } catch {
                result.phase = .unresolved
                if error is CockpitGlobalStopPolicyError {
                    result.detail = "GLOBAL_STOP: Abgleich gehalten."
                } else if error is CockpitScopeStopError {
                    result.detail = "SCOPE_STOP: Originalstop bleibt erhalten."
                } else if error is NativeControlError {
                    result.detail = error.localizedDescription
                    if result.detail?.hasPrefix("ORIGINAL_CALLER_CHANGED:") == true {
                        result.phase = .refused
                    }
                } else {
                    result.detail = "LAUNCH_PROOF_UNAVAILABLE: " + String(reflecting: type(of: error))
                }
            }
            let completed = result
            _ = try await Task.detached(priority: .utility) { try store.finish(completed) }.value
        } catch { CockpitOrchestrationLog.logger.error("delegation launch reconciliation could not settle") }
    }

    private func observeDelegationLaunch(
        _ pending: DelegationLaunchReconciliationReceipt, inbox: DelegationInbox,
    ) async throws -> DelegationLaunchReconciliationReceipt {
        let request = pending.request
        guard let record = try await NativeInstructionJournal.shared.lookup(request.intentID),
              let original = await Task.detached(priority: .utility, operation: {
                  inbox.externalReceipt(id: request.originalDelegationID)
              }).value else { throw NativeControlError("ORIGINAL_LAUNCH_UNAVAILABLE: Kein Originalbeleg.") }
        let launch = record.receipt
        guard let plan = launch.launchPlan, launch.payloadDigest == Self.nativeInstructionPayloadDigest(
            payloadIdentity: plan.contractDigest, text: record.text,
        )
        else { throw NativeControlError("ORIGINAL_PAYLOAD_CHANGED: Originalauftrag und Vertragsdigest passen nicht.") }
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try requireDelegationReconcile(request, original: original, launch: launch, permit: permit, in: inbox)
        let known = workspaceSessions.first { $0.id == launch.target.sessionID }
        guard let proof = try await orchestrationConnector?.existingWorkerLaunchProof(
            accountID: launch.target.accountID, sessionID: launch.target.sessionID,
            historyAccountID: launch.target.accountID, threadID: launch.observedThreadID ?? known?.threadID,
        )
        else {
            throw NativeControlError("LAUNCH_RUNTIME_UNPROVEN: Kein exakt gebundener geladener Originalruntimebeleg.")
        }
        try requireDelegationReconcile(request, original: original, launch: launch, permit: permit, in: inbox)
        try await proof.validateBinding()
        try requireDelegationReconcile(request, original: original, launch: launch, permit: permit, in: inbox)
        let restored = try await prepareDelegationLaunchOriginalRestore(
            pending, launch: launch, original: original, proof: proof, permit: permit, inbox: inbox,
        )
        var result = pending
        result.launchReceiptID = launch.receiptID; result.sessionID = launch.target.sessionID.rawValue.uuidString
        result.threadID = restored.threadID; result.runtimeIdentifier = restored.runtimeIdentifier
        result.backendProcessID = restored.processID; result.backendProcessStartedAt = restored.processStartedAt
        if let reason = restored.unresolvedReason(for: launch) {
            result.phase = .unresolved; result.detail = reason + ": Keine Adoption; Originalstart bleibt ungeklärt."
            return result
        }
        return try await bindObservedDelegationLaunch(
            result, launch: launch, original: original, proof: restored, permit: permit, inbox: inbox,
        )
    }

    private func bindObservedDelegationLaunch(
        _ pending: DelegationLaunchReconciliationReceipt, launch: NativeInstructionReceipt,
        original: ExternalDelegationReceipt, proof: OrchestrationExistingLaunchProof, permit: CockpitGlobalStopPermit,
        inbox: DelegationInbox,
    ) async throws -> DelegationLaunchReconciliationReceipt {
        guard let session = workspaceSessions.first(where: { $0.id == launch.target.sessionID }),
              Self.plannedWorkerMatches(launch, session: session), session.threadID == proof.threadID,
              session.effectiveHistoryAccountID == proof.historyAccountID,
              let connection = try await orchestrationConnector?.existingTerminalConnection(
                  accountID: session.accountID, sessionID: session.id,
                  historyAccountID: session.effectiveHistoryAccountID,
              ), connection.runtimeIdentifier == proof.runtimeIdentifier else {
            throw NativeControlError(
                "LAUNCH_FRONTEND_UNPROVEN: Kein vollständig gebundenes vorhandenes Originalfrontend.",
            )
        }
        let frontend = try verifiedDelegationLaunchFrontend(session, connection: connection)
        let actual = await nativeInstructionTarget(session)
        try await proof.validateBinding()
        guard let current = try await NativeInstructionJournal.shared.lookup(launch.intentID),
              current.receipt == launch else { throw NativeControlError("ORIGINAL_LAUNCH_CHANGED: Kein Retarget.") }
        try requireDelegationReconcile(pending.request, original: original, launch: launch, permit: permit, in: inbox)
        guard try runningSessionReopen(session) == frontend,
              actual.runtimeRevision != nil, actual.threadID == proof.threadID else {
            throw NativeControlError("LAUNCH_FRONTEND_CHANGED: Originalprozessbindung fehlt.")
        }
        // This binding enables the waiting queue. Fresh authority and the durable NoBrief hold precede it.
        try await proof.validateBinding()
        let bound = try await NativeInstructionJournal.shared.bindPlannedLaunch(launch.intentID, to: actual)
        try await proof.validateBinding()
        try requireDelegationReconcile(pending.request, original: original, launch: launch, permit: permit, in: inbox)
        guard bound.observedThreadID == proof.threadID, bound.observedRuntimeRevision == actual.runtimeRevision,
              bound.phase == launch.phase, bound.launchPlan == launch.launchPlan,
              bound.receiptID == launch.receiptID,
              bound.revision == launch.revision + (launch.launchState == .bound ? 0 : 1) else {
            throw NativeControlError("LAUNCH_BINDING_UNCONFIRMED: Originalbeleg nicht vollständig zugeordnet.")
        }
        var result = pending; result.phase = .bound
        result.processID = frontend.0; result.processStartedAt = frontend.1
        result.detail = "LAUNCH_BOUND: Originalbindung autorisiert; "
            + "alter Initialbrief dauerhaft gehalten, kein Goalwrite."
        return result
    }

    private func verifiedDelegationLaunchFrontend(
        _ session: WorkspaceSession, connection: OrchestrationTerminalConnection,
    ) throws -> (Int32, Date) {
        let frontend = try runningSessionReopen(session)
        guard let arguments = RetainedTerminalProcessInspection.arguments(of: frontend.0),
              let endpoint = CockpitDelegationLaunchReconciliation.remoteEndpoint(connection.arguments),
              CockpitDelegationLaunchReconciliation.remoteEndpoint(arguments) == endpoint else {
            throw NativeControlError("LAUNCH_FRONTEND_BACKEND_MISMATCH: Keine Adoption.")
        }
        return frontend
    }

    func requireDelegationReconcile(
        _ request: DelegationLaunchReconciliationRequest, original: ExternalDelegationReceipt,
        launch: NativeInstructionReceipt, permit: CockpitGlobalStopPermit,
        in inbox: DelegationInbox,
    ) throws {
        try Task.checkCancellation()
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        guard isPrimaryWindow, didBootstrapWorkspace, !CockpitRunningSessionMemory.isTerminating else {
            throw NativeControlError("COCKPIT_BINDING_UNAVAILABLE: Aktueller Consumer ist nicht verfügbar.")
        }
        guard request.matchesOriginalCaller(original, launch: launch) else {
            throw NativeControlError(
                "ORIGINAL_CALLER_CHANGED: Gespeicherte Originalidentität/CWD/Parentbindung weicht ab.",
            )
        }
        guard inbox.externalReceipt(id: request.originalDelegationID) == original else {
            throw NativeControlError("ORIGINAL_RECEIPT_CHANGED: Originalquittung während des Abgleichs geändert.")
        }
        guard CockpitDelegationLaunchReconciliation.matchesOriginal(request, original: original, launch: launch) else {
            throw NativeControlError(
                "ORIGINAL_LAUNCH_NOT_RECONCILABLE: Start-/Inputphase oder Zielbindung nicht unverändert.",
            )
        }
        try CockpitScopeStopLatch.shared.requireAllowed(
            session: launch.target.sessionID,
            project: launch.target.projectID,
        )
        try CockpitAccountWorkReserve.shared.requireWork(launch.target.accountID)
        if request.caller.isManaged {
            guard let source = workspaceSessions.first(where: {
                $0.id.rawValue.uuidString.lowercased() == request.caller.sessionID
                    && $0.accountID.rawValue.uuidString.lowercased() == request.caller.accountID
                    && $0.threadID == request.caller.threadID && $0.path == request.caller.cwd
            }) else { throw NativeControlError("SOURCE_BINDING_CHANGED: Originalparent fehlt.") }
            try CockpitScopeStopLatch.shared.requireAllowed(session: source.id, project: source.projectID)
            try CockpitAccountWorkReserve.shared.requireWork(source.accountID)
        } else if !ExternalAgentControlSetting.isOn {
            throw NativeControlError("EXTERNAL_CONTROL_OFF: Öffentliche Externalfreigabe fehlt.")
        }
    }
}
