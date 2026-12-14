import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import ReleaseChannelFeature
import SwiftUI

extension CockpitRootView {
    var sessionPresentations: some View {
        workspacePresentations
            .task(id: newSessionBackgroundKey) {
                await reconcileNewSessionBackground()
                startQueuedNewSessions()
            }
            .cockpitSheet(item: $pendingImportedSessionOpen) { request in
                ImportedSessionOpenSheet(request: request) { permissions in
                    pendingImportedSessionOpen = nil
                    executeOpen(
                        request.request,
                        placement: request.placement,
                        interruptCurrent: request.interruptCurrent,
                        interruptSelected: request.interruptSelected,
                        reviewedPermissions: permissions,
                    )
                }
            }
            .cockpitSheet(item: $pendingImportedSessionRestore) { session in
                ImportedSessionOpenSheet(session: session) { permissions in
                    pendingImportedSessionRestore = nil
                    if scopeStopped(session) {
                        reopenStoppedSession(session, reviewedPermissions: permissions)
                    } else {
                        Task {
                            await restore(
                                session.awaitingRestoration(),
                                focusAfterRestore: true,
                                reviewedPermissions: permissions,
                            )
                        }
                    }
                }
            }
            .cockpitSheet(item: $pendingModelSelection) { request in
                ModelSelectionSheet(
                    request: request,
                    controller: modelCatalogController,
                    submit: { accountID, selection, permissions, memory, policy, workingDirectory, agentMode in
                        applyModelSelection(
                            request,
                            accountID: accountID,
                            selection: selection,
                            permissions: permissions,
                            memory: memory,
                            turnPolicy: policy,
                            workingDirectory: workingDirectory,
                            agentMode: agentMode,
                        )
                    },
                    registerExternalProject: { await projectController.addSessionProject($0) },
                    submitClaude: request.isExistingSession ? nil : { choice in
                        request.isNewChat ? startChat(choice: .claude(choice)) : startClaudeSession(choice)
                    },
                    submitAntigravity: request.isExistingSession ? nil : { choice in
                        startAntigravitySession(choice)
                    },
                    submitTask: { task, provider, accountID, id, planStart in
                        try await admitNewSessionTask(
                            task,
                            projectID: request.session.projectID,
                            provider: provider,
                            accountID: accountID,
                            requestID: id,
                            planStart: planStart,
                        )
                    },
                    submitManualTask: { task, id, choice, planStart in
                        try await submitManualNewSessionTask(task, requestID: id, choice: choice, planStart: planStart)
                    },
                    voice: voiceInputController,
                    dictateTask: { startNewSessionDictation(request) },
                )
            }
            .cockpitSheet(item: $pendingPermissionSelection) { request in
                PermissionSelectionSheet(request: request) { permissions, policy in
                    applyPermissionSelection(request, permissions: permissions, turnPolicy: policy)
                }
            }
            .cockpitSheet(item: $pendingMemorySelection) { request in
                MemorySelectionSheet(request: request) { memory, policy in
                    applyMemorySelection(request, memory: memory, turnPolicy: policy)
                }
            }
    }
}

extension CockpitRootView {
    var newSessionBackgroundKey: String {
        let controller = orchestration
        return "\(isPrimaryWindow)-\(controller?.state.settings.enabled == true)-\(controller?.isPaused == true)"
            + (controller?.sessionStartRequests ?? []).map { message in
                let receipt = NativeInstructionJournal.shared.records[newSessionLaunchIntent(message.id)]?.receipt
                return "\(message.id):\(message.sessionStart?.phase.rawValue ?? ""):\(receipt?.revision ?? -1)"
            }.joined(separator: "|")
    }

    /// The starts the bottom notice stack reports: those of the selected project, or all without one.
    var newSessionStartRequests: [OrchestrationChatMessage] {
        (orchestration?.sessionStartRequests ?? []).filter {
            selectedProjectID == nil || $0.sessionStart?.projectID == selectedProjectID
        }
    }

    /// The app, not the dismissible sheet, owns these unstructured tasks. The durable claim precedes every effect.
    func startQueuedNewSessions() {
        guard isPrimaryWindow, let controller = orchestration else { return }
        // A manual start needs no coordinator assessment, so it does not wait for an enabled orchestrator.
        let assesses = controller.state.settings.enabled && !controller.isPaused
        for request in controller.sessionStartRequests where request.sessionStart?.phase == .queued
            && (assesses || request.sessionStart?.manual != nil) {
            guard CockpitNewSessionBackground.active.insert(request.id).inserted else { continue }
            Task { await runNewSessionBackground(request.id) }
        }
    }

    func retryNewSessionBackground(_ id: UUID) async {
        guard isPrimaryWindow, let controller = orchestration,
              controller.sessionStartRequest(id)?.sessionStart?.phase == .failed,
              CockpitNewSessionBackground.active.insert(id).inserted else { return }
        defer { CockpitNewSessionBackground.active.remove(id); startQueuedNewSessions() }
        do {
            guard try await NativeInstructionJournal.shared.lookup(newSessionLaunchIntent(id)) == nil else {
                try await controller.updateSessionStart(
                    id, phase: .unknown, detail: "Bestehender nativer Start gefunden; nur dieses Ziel abgleichen.",
                )
                return
            }
            if let intake = controller.sessionStartRequest(id)?.sessionStart {
                let execution = try newSessionBackgroundExecution(id, intake: intake)
                try await execution?.requireForEffect()
            }
            CockpitNewSessionTaskOffers.offered.removeValue(forKey: id)
            try await controller.updateSessionStart(id, phase: .queued, detail: "Dieselbe Aufgabe erneut aufgenommen.")
        } catch {
            try? await controller.updateSessionStart(
                id, phase: .failed, detail: "Erneute Aufnahme nicht bestätigt: " + error.localizedDescription,
            )
        }
    }

    func reconcileNewSessionBackground() async {
        guard isPrimaryWindow, let controller = orchestration else { return }
        for request in controller.sessionStartRequests {
            guard let intake = request.sessionStart, !CockpitNewSessionBackground.active.contains(request.id),
                  [.admitting, .assessing, .waiting, .unknown].contains(intake.phase) else { continue }
            var phase = OrchestrationChatMessage.SessionStart.Phase.unknown
            var detail = "Ausgang nach Neustart ungeklärt; nur bestehendes Ziel abgleichen, kein zweiter Start."
            do {
                let tile = SessionID(rawValue: request.id)
                if intake.manual != nil, windowRegistry.hotSession(for: tile) != nil {
                    phase = .succeeded
                    detail = String(localized: "Session mit den gewählten Einstellungen vorhanden.", bundle: .main)
                } else if let record = try await NativeInstructionJournal.shared
                    .lookup(newSessionLaunchIntent(request.id)) {
                    (phase, detail) = try newSessionReceiptStatus(record.receipt, original: request, intake: intake)
                } else if let interrupted = NewSessionStartRecovery.withoutLaunchRecord(
                    phase: intake.phase, isManual: intake.manual != nil,
                ) {
                    (phase, detail) = interrupted
                }
            } catch { detail = "Startabgleich fehlgeschlagen: " + error.localizedDescription }
            guard controller.sessionStartRequest(request.id)?.sessionStart == intake,
                  phase != intake.phase || detail != intake.detail else { continue }
            try? await controller.updateSessionStart(
                request.id, phase: phase, expectedAttempt: intake.attemptID, detail: detail,
            )
        }
    }

    private func newSessionReceiptStatus(
        _ receipt: NativeInstructionReceipt, original: OrchestrationChatMessage,
        intake: OrchestrationChatMessage.SessionStart,
    ) throws -> (OrchestrationChatMessage.SessionStart.Phase, String) {
        guard receipt.target.projectID == intake.projectID,
              receipt.launchPlan?.workingDirectory == intake.projectPath,
              receipt.launchPlan?.requestedGoalDigest == Self.nativeInstructionPayloadDigest(
                  payloadIdentity: "worker-goal/v1", text: normalizedWorkerGoal(original.text) ?? original.text,
              ),
              intake.provider.map({ receipt.launchPlan?.providerIdentifier == $0 }) ?? true,
              intake.accountID.map({ receipt.target.accountID == $0 }) ?? true
        else { throw NativeInstructionJournal.conflict(at: #fileID, line: #line) }
        let status = Self.workerHandoffStatus(receipt)
        guard receipt.launchState == .bound else { return (.unknown, status) }
        switch receipt.phase {
        case .accepted, .resultSubmitted, .verified:
            return (.succeeded, "Native Annahme bestätigt. " + status)
        case .waiting, .sending, .submitted:
            return (.waiting, "Session gebunden; native Annahme noch offen. " + status)
        default:
            return (.unknown, (receipt.detail ?? "Native Annahme ungeklärt.") + " " + status)
        }
    }
}
