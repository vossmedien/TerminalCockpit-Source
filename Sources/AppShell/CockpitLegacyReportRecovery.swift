import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

@MainActor
enum CockpitLegacyReportRecovery {
    static func matchesOriginal(
        _ request: DelegationLaunchReconciliationRequest, original: ExternalDelegationReceipt,
        launch: NativeInstructionReceipt,
    ) -> Bool {
        guard request.isLegacyReportRecovery, let expected = request.legacyReport, !request.caller.isManaged,
              original.id == request.originalDelegationID, !original.externalAgentID.isEmpty, original.hostWait == nil,
              original.mayStillReport || (original.state == .reported && original.legacyReportRecovery != nil),
              let goal = original.goal, !goal.isEmpty, let thread = original.threadID,
              launch.intentID == request.intentID, launch.receiptID == expected.launchReceiptID,
              launch.revision == expected.launchRevision, launch.phase == .submitted, launch.launchState == .bound,
              launch.nativeTurnID == nil, launch.observedThreadID == thread,
              launch.target.threadID == nil || launch.target.threadID == thread,
              UUID(uuidString: original.sessionID ?? "") == launch.target.sessionID.rawValue,
              UUID(uuidString: original.accountID ?? "") == launch.target.accountID.rawValue,
              UUID(uuidString: original.projectID ?? "") == launch.target.projectID.rawValue,
              original.provider == "claude", launch.target.engineIdentifier == "claude",
              let plan = launch.launchPlan, plan.providerIdentifier == "claude",
              plan.parentSessionID == nil, plan.handoffID == request.intentID,
              launch.authorizationScope == "worker-handoff", launch.authorizationID == request.intentID,
              plan.requestedGoalDigest == CockpitRootView.nativeInstructionPayloadDigest(
                  payloadIdentity: "worker-goal/v1", text: goal,
              ) else { return false }
        return true
    }

    /// Resume a committed receipt before asking for permission to perform a new import.
    static func recover(
        _ pending: DelegationLaunchReconciliationReceipt, inbox: DelegationInbox,
        original: ExternalDelegationReceipt, launch: NativeInstructionReceipt,
        content: LegacyReportRecoveryContent,
        performImport: @MainActor () async throws -> LegacyReportRecoveryProvenance,
    ) async throws -> DelegationLaunchReconciliationReceipt {
        guard pending.phase == .checking, pending.originalRestoreClaim == nil,
              matchesOriginal(pending.request, original: original, launch: launch) else {
            throw DelegationLaunchReconciliationError.conflict
        }
        let request = pending.request
        let persisted = try await Task.detached(priority: .utility) {
            try inbox.recoveredLegacyReport(request, launch: launch, content: content)
        }.value
        let recovered: LegacyReportRecoveryProvenance = if let persisted {
            persisted
        } else {
            try await performImport()
        }
        var result = pending
        result.phase = .reportRecovered; result.launchReceiptID = launch.receiptID
        result.sessionID = original.sessionID; result.threadID = original.threadID
        result.recoveredReportDigest = try LegacyReportRecoveryProvenance.digest(recovered)
        result.detail = "LEGACY_REPORT_RECOVERED: ursprüngliche Annahme im vorhandenen Receipt belegt; "
            + "kein Replay, keine nachträgliche Lieferabnahme, Launch und Goal unverändert."
        return result
    }

    /// Runtime absence is only a conflict check; the native accepted report and Goal end are separate proof.
    static func writerHeld(
        observation: DelegationCompletionObservation?, delegation: String, running: Bool, sleeping: Bool,
    ) -> Bool {
        guard let observation, !running, !sleeping else { return true }
        return observation.requests.contains { $0.id == delegation }
            || observation.reports.contains { $0.delegationID == delegation }
            || (observation.handbacks + observation.settledHandbacks).contains { $0.delegationID == delegation }
    }
}

extension CockpitRootView {
    func reconcileAcceptedLegacyReport(
        _ pending: DelegationLaunchReconciliationReceipt, inbox: DelegationInbox,
        store: DelegationLaunchReconciliationInbox,
    ) async {
        let request = pending.request
        guard CockpitDelegationLaunchReconciliation.inFlight.insert(request.id).inserted else { return }
        defer { CockpitDelegationLaunchReconciliation.inFlight.remove(request.id) }
        do {
            var result = pending.phase == .queued
                ? try await Task.detached(priority: .utility) { try store.claim(request) }.value : pending
            do {
                guard result.phase == .checking, result.originalRestoreClaim == nil else {
                    throw DelegationLaunchReconciliationError.conflict
                }
                result = try await recoverAcceptedLegacyReport(result, inbox: inbox, store: store)
            } catch {
                result.phase = .unresolved
                let detail = error is ClaudeAcceptedCockpitReport.Failure
                    ? String(describing: error) : error.localizedDescription
                result.detail = "LEGACY_REPORT_HELD: " + String(detail.prefix(1000))
            }
            let completed = result
            _ = try await Task.detached(priority: .utility) { try store.finish(completed) }.value
        } catch {
            CockpitOrchestrationLog.logger.error("Legacy report observation retained; no replay")
        }
    }

    private func recoverAcceptedLegacyReport(
        _ pending: DelegationLaunchReconciliationReceipt, inbox: DelegationInbox,
        store: DelegationLaunchReconciliationInbox,
    ) async throws -> DelegationLaunchReconciliationReceipt {
        let request = pending.request
        guard let record = try await NativeInstructionJournal.shared.lookup(request.intentID),
              request.legacyReport != nil else { throw DelegationLaunchReconciliationError.conflict }
        let launch = record.receipt
        let original = try await Task.detached(priority: .utility) {
            try inbox.legacyReportReceipt(id: request.originalDelegationID).0
        }.value
        guard CockpitLegacyReportRecovery.matchesOriginal(request, original: original, launch: launch),
              let plan = launch.launchPlan,
              launch.payloadDigest == Self.nativeInstructionPayloadDigest(
                  payloadIdentity: plan.contractDigest, text: record.text,
              ) else { throw DelegationLaunchReconciliationError.conflict }
        let proof = try await readAcceptedLegacyReport(request, original: original, launch: launch)
        let content = LegacyReportRecoveryContent(
            outcome: proof.outcome, summary: proof.summary, path: proof.path, nextStep: proof.nextStep,
            acknowledgedAt: proof.acknowledgedAt, recordDigests: proof.recordDigests,
        )
        return try await CockpitLegacyReportRecovery.recover(
            pending, inbox: inbox, original: original, launch: launch, content: content,
        ) {
            let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
            let observation = try await inbox.completionObservation()
            // No await between the final MainActor guards and the bounded atomic receipt save.
            return try inbox.recoverLegacyReport(request, launch: launch, content: content) {
                try requireLegacyReportEffect(
                    request, original: original, launch: launch, proof: proof, observation: observation,
                    permit: permit, inbox: inbox, store: store,
                )
            }
        }
    }

    private func readAcceptedLegacyReport(
        _ request: DelegationLaunchReconciliationRequest, original: ExternalDelegationReceipt,
        launch: NativeInstructionReceipt,
    ) async throws -> ClaudeAcceptedCockpitReport {
        guard let expected = request.legacyReport, let plan = launch.launchPlan,
              let goal = original.goal, let thread = original.threadID else {
            throw DelegationLaunchReconciliationError.conflict
        }
        return try await Task.detached(priority: .utility) {
            let url = try ClaudeAcceptedCockpitReport.legacySourceURL(
                path: expected.transcriptPath, thread: thread, workingDirectory: plan.workingDirectory,
            )
            return try ClaudeAcceptedCockpitReport.read(
                from: url, delegationID: request.originalDelegationID, threadID: thread,
                workingDirectory: plan.workingDirectory, goal: goal, transcriptDigest: expected.transcriptDigest,
                recordIDs: [expected.callRecordID, expected.resultRecordID, expected.goalRecordID],
                toolUseID: expected.toolUseID,
            )
        }.value
    }

    private func requireLegacyReportEffect(
        _ request: DelegationLaunchReconciliationRequest, original: ExternalDelegationReceipt,
        launch: NativeInstructionReceipt, proof: ClaudeAcceptedCockpitReport,
        observation: DelegationCompletionObservation, permit: CockpitGlobalStopPermit,
        inbox: DelegationInbox, store: DelegationLaunchReconciliationInbox,
    ) throws {
        try Task.checkCancellation()
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        guard isPrimaryWindow, didBootstrapWorkspace, !CockpitRunningSessionMemory.isTerminating,
              ExternalAgentControlSetting.isOn, !request.caller.isManaged,
              request.caller.externalAgentID != nil, proof.sourceUnchanged,
              NativeInstructionJournal.shared.records[request.intentID]?.receipt == launch,
              inbox.externalReceipt(id: original.id) == original,
              CockpitLeadHandbackObservation.snapshot != nil,
              !CockpitLeadHandbackObservation.receipts.contains(where: { $0.delegationID == original.id }),
              try !store.holdsOriginalBrief(launch) else { throw DelegationLaunchReconciliationError.conflict }
        try CockpitScopeStopLatch.shared.requireAllowed(
            session: launch.target.sessionID, project: launch.target.projectID,
        )
        try CockpitAccountWorkReserve.shared.requireWork(launch.target.accountID)
        guard !legacyReportWriterHeld(launch, observation: observation) else {
            throw NativeControlError("LEGACY_REPORT_WRITER_HELD: Originalwriter oder Herkunftsbeobachtung gehalten.")
        }
    }

    private func legacyReportWriterHeld(
        _ launch: NativeInstructionReceipt, observation: DelegationCompletionObservation,
    ) -> Bool {
        let session = launch.target.sessionID
        let runtime = runtimeStore.runtime(for: session)
        let present = runtime != nil || allWorkspaceSessions.contains { $0.id == session }
        let running: Bool = switch runtime?.lifecycle.state {
        case .exited, .failed: false
        default: present
        }
        let resources = CockpitResourceComposition.shared
        return CockpitLegacyReportRecovery.writerHeld(
            observation: observation, delegation: String(launch.intentID.dropFirst("worker-handoff:".count)),
            running: running,
            sleeping: resources.sleeps[session] != nil || resources.unreadableSleepIDs.contains(session),
        )
    }
}
