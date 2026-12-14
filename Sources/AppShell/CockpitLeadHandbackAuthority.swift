import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    func acceptedLeadHandbackRecord(_ intent: String) async throws -> NativeInstructionRecord? {
        guard let record = try await NativeInstructionJournal.shared.lookup(intent) else { return nil }
        if [.unknown, .rejected, .failed].contains(record.receipt.phase) {
            throw LeadHandbackError.nativeBoundary(
                "\(intent): \(record.receipt.phase.rawValue). Owner Projektlead: vorhandenen NativeReceipt "
                    + "konkret auflösen; kein Replay. \(record.receipt.detail ?? "")",
            )
        }
        guard [.accepted, .resultSubmitted, .verified].contains(record.receipt.phase) else { return nil }
        guard record.receipt.nativeTurnID?.isEmpty == false else { throw LeadHandbackError.conflict }
        return record
    }

    /// Source proof is distinct from the permanent lead role. A global receipt grants no parent rights.
    func captureLeadHandback(
        _ pending: PendingDelegationReport, source: NativeInstructionRecord, in inbox: DelegationInbox,
        globalReportID: UUID? = nil,
    ) async throws {
        let id = pending.report.delegationID
        guard !Self.isOpenCodeWorker(id) else { throw LeadHandbackOriginUnavailable() }
        guard let launch = try await NativeInstructionJournal.shared.lookup("worker-handoff:" + id),
              let plan = launch.receipt.launchPlan,
              let worker = workspaceSessions.first(where: { $0.id == launch.receipt.target.sessionID }),
              launch.receipt.launchState == .bound, plan.permissions == worker.permissions,
              plan.workingDirectory == worker.path, Self.continuesLaunch(worker, launch: launch.receipt),
              let controller = orchestration, let binding = controller.projectLead(for: worker.projectID),
              let lead = projectLeadSession(binding),
              let leadIdentity = controller.state.tasks.first(where: {
                  !$0.isArchived && $0.responsibleSession?.sessionID == lead.id
              })?.responsibleSession
        else { throw LeadHandbackError.invalid }
        try await requireLeadHandbackIntake(
            pending, source: source, launch: launch, worker: worker, globalReportID: globalReportID,
        )
        if var existing = try inbox.leadHandback(for: pending.report) {
            existing = try reboundLeadHandback(existing)
            try await requireLeadHandbackAuthority(existing)
            try await queueLeadHandbackReview(existing, originalSummary: pending.report.reviewSummary)
            return
        }
        let origin = try await leadHandbackOrigin(worker)
        let checkout = try await GitWorkspaceService(executor: CockpitGitWorkspace.executor)
            .inspect(URL(fileURLWithPath: worker.path))
        let contract = try leadHandbackContract(launch, worker: worker)
        let receipt = try await inbox.captureLeadHandback(
            pending, origin: origin,
            lead: .init(identity: leadIdentity, workingDirectory: lead.path), sourceRevision: checkout.head,
            contract: contract, evidence: ["native:\(source.receipt.intentID)", "report:\(pending.id)"],
            sourceIntentID: globalReportID.map {
                "global-worker-report:" + $0.uuidString + ":" + Self.nativeInstructionPayloadDigest(
                    payloadIdentity: "worker-report-file/v1", text: pending.data.base64EncodedString(),
                )
            } ?? source.receipt.intentID,
            factCheck: Self.reportFactCheck(pending.report, owned: contract.ownedFiles, in: worker.path),
            precheck: Self.reportPrecheck(pending.report, contract, worker.path, checkout.head),
        )
        try await requireLeadHandbackAuthority(receipt)
        try await queueLeadHandbackReview(receipt, originalSummary: pending.report.reviewSummary)
    }

    /// An OpenCode worker's Goal lives in its plugin; like a Claude worker's, its report stays text.
    private static func isOpenCodeWorker(_ delegationID: String) -> Bool {
        CockpitWorkerLinks.shared.worker(for: delegationID)
            .flatMap { CockpitWorkerLinks.shared.links[$0] }?.provider == "opencode"
    }

    private func leadHandbackOrigin(_ worker: WorkspaceSession) async throws -> LeadHandbackBinding {
        let goal = try await readSessionGoal(worker)
        if worker.isClaudeSession, goal.native == nil {
            throw LeadHandbackOriginUnavailable()
        }
        guard let native = goal.native, let createdAt = native.createdAt,
              let identity = orchestration?.currentContext(forSession: worker.id)?.identity
        else { throw LeadHandbackError.invalid }
        return try .init(
            identity: identity,
            workingDirectory: worker.path,
            goalCreatedAt: createdAt,
            objective: native.objective,
            goalTokenBudget: native.tokenBudget,
        )
    }

    private func requireLeadHandbackIntake(
        _ pending: PendingDelegationReport, source: NativeInstructionRecord, launch: NativeInstructionRecord,
        worker: WorkspaceSession, globalReportID: UUID?,
    ) async throws {
        if source.receipt.authorizationScope == "worker-report" {
            _ = try workerReportAuthority(for: source, launch: launch.receipt, logging: false)
            return
        }
        guard source == launch else { throw LeadHandbackError.conflict }
        if let globalReportID {
            try await requireGlobalLeadHandbackIntake(pending, id: globalReportID, worker: worker)
        } else {
            guard let report = DelegationInbox.standard.externalReceipt(id: pending.report.delegationID)?.report,
                  report.outcome == (pending.report.outcome ?? .success).rawValue,
                  report.summary == ExternalDelegationReceipt.redactedSummary(pending.report.summary)
            else { throw LeadHandbackError.conflict }
        }
    }

    @discardableResult
    func requireLeadHandbackAuthority(
        _ receipt: LeadHandbackReceipt,
    ) async throws -> (worker: WorkspaceSession, goal: SessionGoalSnapshot) {
        guard let controller = orchestration,
              let binding = controller.projectLead(for: receipt.lead.identity.projectID),
              binding.sessionID == receipt.lead.identity.sessionID,
              binding.accountID == receipt.lead.identity.accountID,
              binding.threadID == receipt.lead.identity.threadID,
              let lead = projectLeadSession(binding), lead.path == receipt.lead.workingDirectory,
              let launch = try await NativeInstructionJournal.shared.lookup("worker-handoff:" + receipt.delegationID),
              let worker = workspaceSessions.first(where: { candidate in
                  CockpitLeadHandbackWorker.matches(receipt.origin, current: candidate, launch: launch.receipt) {
                      Self.tileShowed(candidate.id, accountID: $0, threadID: $1)
                  }
              }),
              let plan = launch.receipt.launchPlan, launch.receipt.launchState == .bound,
              [.accepted, .resultSubmitted, .verified].contains(launch.receipt.phase),
              Self.continuesLaunch(worker, launch: launch.receipt), plan.workingDirectory == worker.path,
              plan.permissions == worker.permissions, plan.ownedFiles == receipt.contract.ownedFiles
        else { throw LeadHandbackError.conflict }
        try await requireLeadHandbackWorkerSource(receipt, launch: launch, worker: worker)
        let goal = try await readSessionGoal(worker)
        guard goal.native?.createdAt == receipt.origin.goalCreatedAt, goal.objective == receipt.origin.objective,
              goal.native?.tokenBudget == receipt.origin.goalTokenBudget,
              workspaceSessions.contains(where: {
                  SessionGoalBinding(worker).matches($0)
                      && $0.effectiveHistoryAccountID == worker.effectiveHistoryAccountID
                      && $0.permissions == worker.permissions
                      && CockpitLeadHandbackWorker.matches(
                          receipt.origin, current: $0, launch: launch.receipt,
                          showedEarlier: { Self.tileShowed(worker.id, accountID: $0, threadID: $1) },
                      )
              }), validProjectLeadChat(binding), leadHandbackSession(receipt.lead) != nil
        else { throw LeadHandbackError.conflict }
        return (worker, goal)
    }

    /// An open acceptance follows its lead tile when that tile handed its conversation to another
    /// account/thread, recorded for exactly this tile; the task handover already moved its packages.
    /// A different lead tile never takes it over here (its packages stay owned by the original task).
    /// Global worker reports (chat-pinned provenance) and open external delivery gates (their later
    /// decisions anchor in the original conversation) stay bound. The full authority check still runs.
    func reboundLeadHandback(_ receipt: LeadHandbackReceipt) throws -> LeadHandbackReceipt {
        let old = receipt.lead.identity
        guard !receipt.sourceIntentID.hasPrefix("global-worker-report:"),
              receipt.decision?.outcome != .externalDeliveryGate || receipt.deliverySubmission != nil,
              let controller = orchestration, let binding = controller.projectLead(for: old.projectID),
              binding.sessionID == old.sessionID,
              binding.accountID != old.accountID || binding.threadID != old.threadID,
              let lead = projectLeadSession(binding), lead.path == receipt.lead.workingDirectory,
              let identity = controller.state.tasks.first(where: {
                  !$0.isArchived && $0.responsibleSession?.sessionID == lead.id
              })?.responsibleSession,
              identity.accountID == binding.accountID, identity.threadID == binding.threadID,
              let thread = old.threadID, Self.tileShowed(lead.id, accountID: old.accountID, threadID: thread)
        else { return receipt }
        return try DelegationInbox.standard.rebindLeadHandback(
            digest: receipt.reportDigest, from: receipt.lead,
            to: .init(identity: identity, workingDirectory: lead.path),
        )
    }

    /// Review/delivery intents of a rebound acceptance address the lead's current conversation:
    /// the earlier intent stays bound to the conversation it was sent to.
    static func leadHandbackIntent(_ kind: String, _ receipt: LeadHandbackReceipt) -> String {
        let generation = receipt.previousLeads?.count ?? 0
        return "lead-handback:\(kind):\(receipt.reportDigest):\(receipt.sourceRevision)"
            + (generation > 0 ? ":lead-\(generation)" : "")
    }

    func leadHandbackSession(_ binding: LeadHandbackBinding) -> WorkspaceSession? {
        workspaceSessions.first {
            $0.id == binding.identity.sessionID && $0.accountID == binding.identity.accountID
                && $0.projectID == binding.identity.projectID && $0.threadID == binding.identity.threadID
                && $0.path == binding.workingDirectory
        }
    }

    func leadHandbackReadiness(_ native: NativeInstructionReceipt) async -> NativeInstructionReadiness {
        do {
            guard let digest = native.authorizationID,
                  let receipt = try DelegationInbox.standard.leadHandback(digest: digest),
                  let record = try await NativeInstructionJournal.shared.lookup(native.intentID),
                  record.receipt == native, record.senderIdentifier == SessionInputSender.peer.rawValue,
                  native.authorizationScope == "lead-handback"
            else { return .reject("Originalreport oder Revisionsbindung fehlt; zuständig ist der Projektlead.") }
            let worker = try await requireLeadHandbackAuthority(receipt).worker
            let isWorker = native.intentID.hasPrefix("lead-handback:decision:")
            let reviewIntents = ["review", "delivery", "review-decision-required", "delivery-decision-required"]
                .map { Self.leadHandbackIntent($0, receipt) }
            guard isWorker ? native.intentID == Self.leadHandbackDecisionIntent(receipt)
                : reviewIntents.contains(native.intentID) else { throw LeadHandbackError.conflict }
            let target = isWorker ? worker : leadHandbackSession(receipt.lead)
            guard let target, Self.matchesNativeSession(native, actual: target),
                  !isWorker || receipt.decision != nil else { throw LeadHandbackError.conflict }
            try requireLeadHandbackRestoredProcess(receipt, target: target, intent: native.intentID)
            try requireExternalNoteAllowed(target, allowManagedChat: !isWorker)
            return .ready
        } catch {
            return .wait("Lead-Abnahme wartet auf Originalbindung/Freigabe. Owner: Projektlead; "
                + "konkrete Account-, Goal-, STOP- oder Reservegrenze im Originalauftrag auflösen.")
        }
    }

    func leadHandbackPurpose(
        for record: NativeInstructionRecord, target: OrchestrationSessionIdentity,
    ) async throws -> OrchestrationHandbackPurpose? {
        guard record.receipt.authorizationScope == "lead-handback" else { return nil }
        guard case .ready = await leadHandbackReadiness(record.receipt),
              let digest = record.receipt.authorizationID,
              let receipt = try DelegationInbox.standard.leadHandback(digest: digest),
              let createdAt = receipt.origin.goalCreatedAt else { throw LeadHandbackError.conflict }
        let worker = try await requireLeadHandbackAuthority(receipt).worker
        let isWorker = record.receipt.intentID == Self.leadHandbackDecisionIntent(receipt)
        let bound = isWorker ? OrchestrationSessionIdentity(
            accountID: worker.accountID, projectID: worker.projectID, sessionID: worker.id,
            threadID: worker.threadID, runtimeIdentifier: target.runtimeIdentifier,
        ) : receipt.lead.identity
        guard target.sessionID == bound.sessionID, target.accountID == bound.accountID,
              target.projectID == bound.projectID, target.threadID == bound.threadID
        else { throw LeadHandbackError.conflict }
        return .init(
            recipient: isWorker ? .originalWorker : .projectLead,
            actionID: record.receipt.receiptID, target: target,
            reportDigest: digest, sourceRevision: receipt.sourceRevision, originGoalCreatedAt: createdAt,
        )
    }

    private func leadHandbackContract(_ launch: NativeInstructionRecord, worker: WorkspaceSession) throws
        -> DelegationContract {
        if let link = CockpitWorkerLinks.shared.links[worker.id], let contract = link.contract {
            return contract
        }
        // Recover only the stable contract section emitted by WorkerBrief, never infer a user's scope.
        guard let start = launch.text.range(of: "Abnahmekriterien:\n", options: .backwards),
              let files = launch.receipt.launchPlan?.ownedFiles else { throw LeadHandbackError.invalid }
        let lines = launch.text[start.upperBound...].components(separatedBy: "\n")
        let criteria = lines.prefix { $0.hasPrefix("- ") }.map { String($0.dropFirst(2)) }
        func field(_ prefix: String) -> String? {
            lines.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        }
        let contract = DelegationContract(
            acceptanceCriteria: criteria,
            ownedFiles: files,
            checkBudget: field("Prüfbudget: "),
            stopCondition: field("Stop-Bedingung: ") ?? "",
        )
        guard contract.missingFields.isEmpty else { throw LeadHandbackError.invalid }
        return contract
    }
}

/// A Claude worker's Goal has no native creation binding, so no structured lead acceptance can bind
/// it (`readClaudeSessionGoal` reads the transcript); an OpenCode worker's Goal lives in its plugin.
/// Its confirmed report text is the lead's input.
struct LeadHandbackOriginUnavailable: Error {}
