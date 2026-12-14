import CompanionAPI
import CompanionFeature
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// Starts the one original project-lead request advertised by a dormant project. A dormant
    /// assignment has no terminal or thread yet, so this intentionally cannot manufacture a
    /// `CompanionSessionBinding` or project-chat receipt before the native launch binds one.
    func sendCompanionFirstProjectLeadMessage(_ command: CompanionCommand) async -> CompanionCommandResult.Reason? {
        guard command.action == .projectChat, command.targetBinding == nil,
              let request = command.projectRequest, request.isCurrent(),
              let execution = try? companionExecution(command), execution.target == nil,
              execution.requiredLevel >= .steer else { return .targetGone }
        await untilProjectLeadInventoryIsReady(sourceIsCurrent: { execution.isCurrent })
        guard companionFirstProjectLeadRequestIsCurrent(request, commandID: command.commandID) else {
            return .targetGone
        }
        guard let text = await companionProjectLeadText(command, execution: execution) else { return .failed }
        if let lead = existingLead(for: request, commandID: command.commandID) {
            return await sendCompanionMessage(text, to: lead, command: command, execution: execution)
        }
        let outcome = await sendAutomaticProjectLeadRequest(
            text, projectID: ProjectID(rawValue: request.projectID), requestID: command.commandID,
            execution: execution,
            sourceIsCurrent: {
                execution.isCurrent
                    && companionFirstProjectLeadRequestIsCurrent(request, commandID: command.commandID)
            },
        )
        return recordCompanionFirstProjectLeadOutcome(
            outcome, command: command, request: request,
        )
    }

    /// The lead this request reaches as an ordinary input. Not the original request that provisioned
    /// it: that one keeps its launch receipt.
    private func existingLead(for request: CompanionProjectChatRequest, commandID: UUID) -> ProjectLeadBinding? {
        guard let controller = orchestration,
              case let .bound(lead) = controller.projectLeadAssignmentStatus(
                  for: ProjectID(rawValue: request.projectID),
              ), lead.id == request.assignmentID else { return nil }
        let isOriginal = (controller.state.settings.projectLeadAssignments ?? []).contains {
            $0.id == request.assignmentID && $0.provisioning?.requestID == commandID
        }
        return isOriginal ? nil : lead
    }

    /// No F/B binding stands behind this message, so it needs none: the device was checked here, and
    /// from then on it is the lead's ordinary durable input. It wakes the lead, survives a restart
    /// (a device permit lives in memory) and stays under STOP and the lead binding. Nothing is
    /// prepared for it: a preparation could retire a closed lead on a reserved account.
    private func sendCompanionMessage(
        _ text: String, to lead: ProjectLeadBinding, command: CompanionCommand, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        do { try await execution.requireForEffect() }
        catch { return .notPermitted }
        let outcome = await sendProjectLeadMessage(text, binding: lead, requestID: command.commandID)
        guard let native = nativeInstructionReceipt(intentID: command.commandID.uuidString),
              native.projectLead == lead else {
            if case let .failed(detail) = outcome {
                CockpitCompanion.shared.bridge.explainCommand(command.commandID, detail)
            }
            return .failed
        }
        return recordMessageToUnboundLead(native, command: command)
    }

    /// A claim is allowed to change dormant into provisioning, but it cannot change the original
    /// project, assignment, request ID or reserved Session ID. This is deliberately not a binding:
    /// the first actual F/B binding is published only after the native lead exists.
    func companionFirstProjectLeadRequestIsCurrent(
        _ request: CompanionProjectChatRequest, commandID: UUID,
    ) -> Bool {
        guard let project = projectController.listedProjects.first(where: {
            $0.id.rawValue == request.projectID && $0.canonicalPath == request.projectPath
        }), projectController.isReachable(project), automaticProjectLeadInventoryIsReady,
        let controller = orchestration else { return false }
        let assignments = (controller.state.settings.projectLeadAssignments ?? []).filter {
            $0.projectID == project.id
        }
        // A lead bound by hand has no assignment of its ID; its request carries the binding's.
        guard (assignments.count == 1 && assignments[0].id == request.assignmentID)
            || existingLead(for: request, commandID: commandID) != nil else { return false }
        return Self.companionFirstProjectLeadRequestMatches(
            request, commandID: commandID,
            status: controller.projectLeadAssignmentStatus(for: project.id),
            originalRequestID: assignments.first?.provisioning?.requestID, now: Date(),
        )
    }

    static func companionFirstProjectLeadRequestMatches(
        _ request: CompanionProjectChatRequest, commandID: UUID,
        status: ProjectLeadAssignmentStatus, originalRequestID: UUID? = nil, now: Date = Date(),
    ) -> Bool {
        guard request.assignmentID.uuidString == request.revision else { return false }
        switch status {
        case let .dormant(assignment):
            return request.isCurrent(now: now) && assignment.id == request.assignmentID
                && assignment.projectID.rawValue == request.projectID && assignment.provisioning == nil
        case let .provisioning(assignment):
            return assignment.id == request.assignmentID && assignment.projectID.rawValue == request.projectID
                && assignment.provisioning?.requestID == commandID
                && assignment.provisioning?.sessionID == assignment.provisioningSessionID
        case let .bound(binding):
            // The original request, or any message while the lead advertises this request: it has no
            // published binding. `originalRequestID` stays set for good once a lead was provisioned.
            return binding.id == request.assignmentID && binding.projectID.rawValue == request.projectID
                && (originalRequestID == commandID || request.isCurrent(now: now))
        case .unassigned, .unresolved:
            return false
        }
    }

    private func recordCompanionFirstProjectLeadOutcome(
        _ outcome: UserInstructionOutcome, command: CompanionCommand, request: CompanionProjectChatRequest,
    ) -> CompanionCommandResult.Reason? {
        switch outcome {
        case let .failed(detail):
            CockpitCompanion.shared.bridge.explainCommand(command.commandID, detail)
            return .failed
        case let .deliveryUnclear(_, detail):
            CockpitCompanion.shared.bridge.explainCommand(command.commandID, detail, waitsForFreeInput: true)
        case .waitingForFreeInput:
            CockpitCompanion.shared.bridge.explainCommand(
                command.commandID,
                "Der ursprüngliche Projekt-Lead wird vorbereitet; die native Annahme wird noch bestätigt.",
                waitsForFreeInput: true,
            )
        case .awaitingAcceptance:
            CockpitCompanion.shared.bridge.explainCommand(
                command.commandID,
                "Der ursprüngliche Projekt-Lead startet; die native Annahme wird noch bestätigt.",
                waitsForFreeInput: true,
            )
        case .delivered:
            CockpitCompanion.shared.bridge.explainCommand(
                command.commandID,
                "Der ursprüngliche Projekt-Lead wurde gestartet; die native Bindung wird noch bestätigt.",
                waitsForFreeInput: true,
            )
        }
        guard let native = nativeInstructionReceipt(intentID: request.assignmentID.uuidString),
              native.receiptID == request.assignmentID,
              native.intentID == request.assignmentID.uuidString,
              native.target.projectID.rawValue == request.projectID,
              native.launchPlan?.workingDirectory == request.projectPath else {
            return .failed
        }
        // The watcher reports this original native receipt under the iPhone command ID. It never
        // retries the launch, and it cannot publish a made-up terminal binding.
        CockpitCompanionQueuedInstructions.watch(command.commandID, receipt: native.receiptID)
        return .alreadyProcessed
    }

    /// An existing lead took it as an ordinary native input: its journal settles it like any other.
    private func recordMessageToUnboundLead(
        _ native: NativeInstructionReceipt, command: CompanionCommand,
    ) -> CompanionCommandResult.Reason? {
        CockpitCompanionQueuedInstructions.watch(command.commandID, receipt: native.receiptID)
        CockpitCompanion.shared.bridge.explainCommand(
            command.commandID, native.detail ?? "Der Lead bekommt die Nachricht, sobald seine Eingabe frei ist.",
            waitsForFreeInput: native.phase == .waiting,
        )
        switch native.phase {
        case .accepted, .resultSubmitted, .verified: return nil
        case .rejected: return .notPermitted
        case .failed: return .failed
        default: return .alreadyProcessed
        }
    }

    /// Root supplies its existing current F/B observation. The predicate is rechecked at native effect time.
    func sendCompanionProjectLeadMessage(
        _ command: CompanionCommand, execution: CockpitCompanionExecution,
        currentBinding: @escaping @MainActor @Sendable () async -> CompanionSessionBinding?,
    ) async -> CompanionCommandResult.Reason? {
        guard let (lead, bound) = await projectLeadCompanionExecution(
            command, execution: execution, currentBinding: currentBinding,
        ) else { return .targetGone }
        do { try await bound.requireForEffect() }
        catch { return .notPermitted }
        guard let text = await companionProjectLeadText(command, execution: bound) else { return .notPermitted }
        let outcome = await sendProjectLeadMessage(text, binding: lead, requestID: command.commandID, execution: bound)
        guard let native = nativeInstructionReceipt(intentID: command.commandID.uuidString),
              native.projectLead == lead else {
            if case let .failed(detail) = outcome {
                CockpitCompanion.shared.bridge.explainCommand(
                    command.commandID,
                    detail,
                )
            }
            return .failed
        }
        guard let receipt = Self.companionProjectReceipt(native, command: command) else { return .targetGone }
        CockpitCompanionQueuedInstructions.watch(command.commandID, receipt: native.receiptID)
        CockpitCompanion.shared.bridge.recordReceipt(receipt, for: command)
        CockpitCompanion.shared.bridge.explainCommand(
            command.commandID, native.detail ?? "Native Zustellung wird abgeglichen.",
            waitsForFreeInput: native.phase == .waiting,
        )
        // Root's existing journal settlement must publish the same receipt and accepted-turn reply later.
        switch native.phase {
        case .accepted, .resultSubmitted, .verified: return nil
        case .rejected: return .notPermitted
        default: return .alreadyProcessed
        }
    }

    func companionProjectLeadText(
        _ command: CompanionCommand, execution: CockpitCompanionExecution,
    ) async -> String? {
        await companionTextWithImage(command, execution: execution)
    }

    /// The command's words plus where its stored iPhone picture lies on this Mac; just the words
    /// without a picture. Nil when the picture could not be stored or the command lost its permit
    /// meanwhile. `inline` keeps one line for an answer typed into a terminal dialog.
    func companionTextWithImage(
        _ command: CompanionCommand, execution: CockpitCompanionExecution, inline: Bool = false,
    ) async -> String? {
        let text = command.text ?? ""
        guard let image = command.imageData else { return text }
        guard let file = try? await Task.detached(
            operation: { try CompanionImageInbox.standard.store(image, commandID: command.commandID) },
        ).value else { return nil }
        do { try await execution.requireForEffect() }
        catch { return nil }
        return inline
            ? CompanionImageInbox.inlineText(text, image: file) : CompanionImageInbox.chatText(text, image: file)
    }

    private func projectLeadCompanionExecution(
        _ command: CompanionCommand, execution: CockpitCompanionExecution,
        currentBinding: @escaping @MainActor @Sendable () async -> CompanionSessionBinding?,
    ) async -> (ProjectLeadBinding, CockpitCompanionExecution)? {
        guard command.action == .projectChat, let original = command.targetBinding,
              let slotID = original.leadBindingID, command.commandID == execution.permit.authentication.requestID,
              let lead = orchestration?.projectLead(for: ProjectID(rawValue: original.projectID)),
              lead.id == slotID, lead.sessionID.rawValue == original.sessionID,
              lead.accountID.rawValue == original.accountID,
              lead.historyAccountID.rawValue == original.historyAccountID,
              lead.threadID == original.threadID, let session = projectLeadSession(lead),
              projectController.listedProjects.contains(where: {
                  $0.id == lead.projectID && $0.canonicalPath == original.projectPath
              }),
              await currentBinding().map({ original.matches($0) }) == true else { return nil }
        let bound = execution.targeting(
            session,
            validateNativeBinding: {
                guard await currentBinding().map({ original.matches($0) }) == true else {
                    throw CompanionEnvelopeFailure.invalidIdentity
                }
            },
        )
        return (lead, bound)
    }

    static func companionProjectReceipt(
        _ native: NativeInstructionReceipt, command: CompanionCommand,
    ) -> CompanionCommandReceipt? {
        guard let binding = command.targetBinding, native.intentID == command.commandID.uuidString,
              native.target.sessionID.rawValue == binding.sessionID,
              native.target.projectID.rawValue == binding.projectID,
              native.target.accountID.rawValue == binding.accountID,
              native.target.threadID == binding.threadID,
              native.projectLead?.id == binding.leadBindingID else { return nil }
        var receipt = CompanionCommandReceipt(
            commandID: command.commandID, binding: binding, intentID: native.intentID,
            phase: native.phase.rawValue, updatedAt: native.updatedAt,
        )
        receipt.nativeReceiptID = native.receiptID.uuidString
        receipt.nativeTurnID = native.nativeTurnID
        receipt.acceptedAt = native.queuedAt
        if [.accepted, .resultSubmitted, .verified].contains(native.phase) {
            receipt.nativeDeliveryObservedAt = native.updatedAt
        }
        if native.phase == .verified {
            receipt.effectObservedAt = native.updatedAt
        }
        if [.resultSubmitted, .verified].contains(native.phase) {
            receipt.resultObservedAt = native.updatedAt
        }
        receipt.waitReason = native.detail
        receipt.source = "NativeInstructionJournal"
        receipt.actionSlotID = native.projectLead?.id.uuidString
        return receipt
    }
}
