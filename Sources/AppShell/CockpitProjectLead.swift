import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    func requireProjectLeadTransferInputClear(_ source: WorkspaceSession) throws {
        guard let binding = orchestration?.projectLead(for: source.projectID),
              binding.sessionID == source.id, binding.accountID == source.accountID,
              binding.historyAccountID == source.effectiveHistoryAccountID,
              binding.threadID == source.threadID else { return }
        guard projectLeadTransferHasNoPendingInput(binding) else { throw ProjectLeadBindingError.invalid }
    }

    /// Account transfer keeps the same lead, thread and history; only its active auth changes.
    func rebindTransferredProjectLead(from source: WorkspaceSession, to target: WorkspaceSession) async throws {
        guard source.accountID != target.accountID, let controller = orchestration,
              Self.isExplicitProjectLeadRole(CockpitSessionRoles.shared.roles[source.id]?.name ?? ""),
              let original = controller.projectLead(for: source.projectID),
              original.sessionID == source.id, original.accountID == source.accountID,
              original.historyAccountID == source.effectiveHistoryAccountID,
              original.threadID == source.threadID else { return }
        guard target.id == source.id, target.projectID == source.projectID,
              target.threadID == original.threadID,
              target.effectiveHistoryAccountID == original.historyAccountID,
              workspaceSessions.filter({ $0.id == target.id }).count == 1,
              Self.blockingAccountTransferLeadInput(
                  NativeInstructionJournal.shared.records.values.map(\.receipt), binding: original,
              ) == nil else { throw ProjectLeadBindingError.invalid }
        let rebound = Self.transferredProjectLeadBinding(original, target: target)
        try await controller.bindProjectLead(rebound)
        guard controller.projectLead(for: target.projectID) == rebound,
              projectLeadSession(rebound) != nil else { throw ProjectLeadBindingError.invalid }
    }

    static func transferredProjectLeadBinding(
        _ original: ProjectLeadBinding, target: WorkspaceSession,
    ) -> ProjectLeadBinding {
        ProjectLeadBinding(
            id: original.id, projectID: original.projectID, sessionID: original.sessionID,
            accountID: target.accountID, historyAccountID: original.historyAccountID,
            threadID: original.threadID,
        )
    }

    private func projectLeadTransferHasNoPendingInput(_ binding: ProjectLeadBinding) -> Bool {
        !NativeInstructionJournal.shared.records.values.contains {
            $0.receipt.projectLead == binding && ($0.receipt.phase == .waiting || $0.receipt.phase == .sending)
        }
    }

    func projectLeadSession(_ binding: ProjectLeadBinding) -> WorkspaceSession? {
        workspaceSessions.session(binding.sessionID).flatMap {
            $0.projectID == binding.projectID
                && $0.accountID == binding.accountID && $0.effectiveHistoryAccountID == binding.historyAccountID
                && $0.threadID == binding.threadID ? $0 : nil
        }
    }

    func bindProjectLead(_ session: WorkspaceSession) async throws {
        guard let controller = orchestration, let thread = session.threadID,
              projectController.listedProjects.contains(where: { $0.id == session.projectID }),
              workspaceSessions.contains(where: {
                  $0.id == session.id && $0.projectID == session.projectID && $0.accountID == session.accountID
                      && $0.threadID == thread && $0.effectiveHistoryAccountID == session.effectiveHistoryAccountID
              }) else { throw ProjectLeadBindingError.invalid }
        if let existing = controller.projectLead(for: session.projectID),
           projectLeadSession(existing)?.id == session.id {
            return
        }
        let binding = ProjectLeadBinding(
            projectID: session.projectID, sessionID: session.id, accountID: session.accountID,
            historyAccountID: session.effectiveHistoryAccountID, threadID: thread,
        )
        try await controller.bindProjectLead(binding)
        // Whoever is chosen holds the role, so the assigned tile takes nothing over from this choice.
        CockpitSessionRoles.shared.set(.init(name: "Projekt-Lead", color: .purple), for: session.id)
        await rejectReboundProjectLeadInputs(binding)
    }

    /// Automatic adoption/completion never replaces an existing recipient or changes its Goal.
    func bindAutomaticProjectLead(
        _ session: WorkspaceSession, assignment: ProjectLeadAssignment,
    ) async throws -> ProjectLeadBinding {
        guard let controller = orchestration, let thread = session.threadID,
              session.projectID == assignment.projectID,
              projectController.listedProjects.filter({ $0.id == session.projectID }).count == 1,
              workspaceSessions.filter({ $0.id == session.id }).count == 1 else {
            throw ProjectLeadBindingError.invalid
        }
        let binding = ProjectLeadBinding(
            id: assignment.id, projectID: session.projectID, sessionID: session.id, accountID: session.accountID,
            historyAccountID: session.effectiveHistoryAccountID, threadID: thread,
        )
        guard projectLeadSession(binding) != nil else { throw ProjectLeadBindingError.invalid }
        try await controller.bindAssignedProjectLead(binding, assignment: assignment)
        guard controller.projectLead(for: session.projectID) == binding, projectLeadSession(binding) != nil else {
            throw ProjectLeadBindingError.invalid
        }
        await rejectReboundProjectLeadInputs(binding)
        return binding
    }

    private static let leadInputMoved = "An den aktuellen Projekt-Lead übergeben."

    /// Invalidate waiting inputs even when the old lead is stopped and its delivery loop cannot run.
    /// A user's unsent message is the exception: it follows the current lead.
    func rejectReboundProjectLeadInputs(_ binding: ProjectLeadBinding) async {
        let journal = NativeInstructionJournal.shared
        let waiting = journal.records.values.filter {
            $0.receipt.projectLead?.projectID == binding.projectID && $0.receipt.projectLead != binding
                && $0.receipt.phase == .waiting && !followsCurrentProjectLead($0.receipt)
        }
        for record in waiting {
            let moved = await movesExternalReportNotice(record)
            // CAS refuses a concurrently begun send; its final authority guard then reconciles unknown.
            _ = try? await journal.transition(
                record.receipt.intentID, to: .rejected,
                detail: moved ? Self.leadInputMoved : "Projekt-Lead wurde geändert; keine Eingabe gesendet.",
            )
        }
    }

    /// Direct user input goes through the existing durable native queue, never the global chat evaluator.
    func sendProjectLeadMessage(
        _ text: String, binding: ProjectLeadBinding, requestID: UUID,
        execution: CockpitCompanionExecution? = nil,
    ) async -> UserInstructionOutcome {
        guard orchestration?.projectLead(for: binding.projectID) == binding,
              let session = projectLeadSession(binding),
              !CockpitNativeThreadMutation.isInProgress(session.id) else {
            return .failed(detail: "Der Projekt-Lead wurde geändert. Die Nachricht wurde nicht gesendet.")
        }
        let scope = execution == nil ? ProjectLeadBinding.userInstructionScope
            : CockpitCompanionQueuedInstructions.directScope
        let intent = requestID.uuidString
        let authorizationID = execution == nil ? binding.id.uuidString : intent
        do {
            let bound = try projectLeadCompanionExecution(
                execution, session: session, binding: binding, requestID: requestID,
            )
            try await bound?.requireForEffect()
            if let repeated = try await existingProjectLeadMessage(
                intent: intent, text: text, binding: binding, scope: scope, authorizationID: authorizationID,
            ) {
                return repeated
            }
            var proposed = await makeNativeInstructionReceipt(
                intentID: intent, payloadIdentity: scope, text: text, into: session,
                authorizationID: authorizationID, authorizationScope: scope,
            )
            proposed.projectLead = binding
            guard !CockpitNativeThreadMutation.isInProgress(session.id),
                  validProjectLeadInstruction(proposed) else { throw ProjectLeadBindingError.invalid }
            if let bound {
                try await bound.requireForEffect()
                configureCompanionInstructionAuthorization()
                try CockpitCompanionExecutionRegistry.bind(bound, to: intent)
            }
            let receipt = await enqueueNativeInstruction(proposed, text: text, sender: .user)
            if receipt.phase == .waiting {
                deliverQueuedInputs()
            }
            return .init(receipt: receipt)
        } catch {
            return .failed(detail: "Die ursprüngliche Lead- oder Gerätefreigabe gilt nicht mehr; nichts gesendet.")
        }
    }

    private func existingProjectLeadMessage(
        intent: String, text: String, binding: ProjectLeadBinding, scope: String, authorizationID: String,
    ) async throws -> UserInstructionOutcome? {
        guard let old = try await NativeInstructionJournal.shared.lookup(intent) else { return nil }
        guard old.text == text, old.receipt.projectLead == binding,
              old.receipt.authorizationScope == scope, old.receipt.authorizationID == authorizationID,
              old.receipt.payloadDigest == Self.nativeInstructionPayloadDigest(
                  payloadIdentity: scope, text: text,
              ) else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        return .init(receipt: old.receipt)
    }

    private func projectLeadCompanionExecution(
        _ execution: CockpitCompanionExecution?, session: WorkspaceSession,
        binding: ProjectLeadBinding, requestID: UUID,
    ) throws -> CockpitCompanionExecution? {
        guard let execution else { return nil }
        guard execution.permit.authentication.requestID == requestID else {
            throw ProjectLeadBindingError.invalid
        }
        return execution.targeting(
            session,
            stillCurrent: { projectLeadSession(binding) != nil
                && orchestration?.projectLead(for: binding.projectID) == binding
            },
        )
    }

    func validProjectLeadInstruction(_ receipt: NativeInstructionReceipt) -> Bool {
        guard let binding = receipt.projectLead else { return false }
        return orchestration?.projectLead(for: binding.projectID) == binding
            && binding.owns(receipt.target) && projectLeadSession(binding) != nil
    }

    func requireProjectLeadInstructionExecution(_ receipt: NativeInstructionReceipt) throws {
        guard let binding = receipt.projectLead else { return }
        guard validProjectLeadInstruction(receipt),
              let session = projectLeadSession(binding), !scopeStopped(session),
              runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
              !CockpitRunningSessionMemory.isTerminating else { throw SessionInputNotWanted() }
    }

    func projectLeadInstructionReadiness(_ receipt: NativeInstructionReceipt) -> NativeInstructionReadiness {
        if let device = forwardedDeviceCopyReadiness(receipt) {
            return device
        }
        if let binding = receipt.projectLead,
           CockpitNativeThreadMutation.isInProgress(binding.sessionID) {
            return .wait("Das Konto des Projekt-Leads wird gewechselt.")
        }
        if followsCurrentProjectLead(receipt) || waitsForProjectLeadCopy(receipt) {
            return .wait("Der Projekt-Lead wurde gewechselt; die Nachricht folgt dem aktuellen Lead.")
        }
        guard let binding = receipt.projectLead, validProjectLeadInstruction(receipt),
              receipt.authorizationID == binding.id.uuidString,
              let session = projectLeadSession(binding) else {
            return .reject("Die ursprüngliche Projekt-Lead-Bindung hat sich geändert.")
        }
        guard !scopeStopped(session) else { return .wait("Das Projekt oder sein Lead wurde angehalten.") }
        guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else {
            return .wait("Der ursprüngliche native Projekt-Lead ist noch nicht verbunden.")
        }
        return .ready
    }

    /// Bind an initially disconnected frontend once; later generation changes never authorize replay.
    func prepareProjectLeadInstruction(_ record: NativeInstructionRecord) async throws -> NativeInstructionRecord {
        guard let binding = record.receipt.projectLead, record.receipt.phase == .waiting else { return record }
        guard !CockpitNativeThreadMutation.isInProgress(binding.sessionID) else { return record }
        await reconnectDormantProjectLeadIfEligible(record.receipt, binding: binding)
        let journal = NativeInstructionJournal.shared
        guard validProjectLeadInstruction(record.receipt) else {
            if followsCurrentProjectLead(record.receipt) {
                try await followProjectLeadInput(record)
                return try await journal.lookup(record.receipt.intentID) ?? record
            }
            let moved = await movesExternalReportNotice(record)
            try await journal.transition(
                record.receipt.intentID, to: .rejected,
                detail: moved ? Self.leadInputMoved : "Projekt-Lead wurde geändert.",
            )
            return try await journal.lookup(record.receipt.intentID) ?? record
        }
        guard record.receipt.dispatchRuntimeRevision == nil, let session = projectLeadSession(binding),
              !scopeStopped(session), runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else {
            return record
        }
        let target = await nativeInstructionTarget(session)
        guard validProjectLeadInstruction(record.receipt), binding.owns(target),
              let revision = target.runtimeRevision,
              journal.records[record.receipt.intentID]?.receipt == record.receipt else {
            throw SessionInputNotReady()
        }
        try await journal.transition(record.receipt.intentID, to: .waiting, projectLeadRuntimeRevision: revision)
        return try await journal.lookup(record.receipt.intentID) ?? record
    }
}
