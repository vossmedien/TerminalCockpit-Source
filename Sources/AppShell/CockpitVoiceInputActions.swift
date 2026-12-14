import Foundation
import VoiceInputFeature

enum SessionDictationCapability {
    static func isDictating(
        isTargetSession: Bool,
        isCapturing: Bool,
    ) -> Bool {
        isTargetSession && isCapturing
    }

    static func canDictate(
        voiceInputAvailable: Bool,
        isPrimaryWindow: Bool,
        isRuntimeInteractive: Bool,
        hasActiveVoiceInput: Bool,
        isTargetSession: Bool,
        canStopActiveCapture: Bool,
        canRetryFailedCapture: Bool,
    ) -> Bool {
        guard voiceInputAvailable, isPrimaryWindow else { return false }
        guard hasActiveVoiceInput else { return isRuntimeInteractive }
        guard isTargetSession else { return false }
        return canStopActiveCapture || (canRetryFailedCapture && isRuntimeInteractive)
    }
}

extension CockpitRootView {
    var voiceInputTargetSession: WorkspaceSession? {
        if let target = voiceInputController.targetSessionID {
            return workspaceSessions.first { $0.id == target }
        }
        return activeCommandSession
    }

    func isDictating(in session: WorkspaceSession) -> Bool {
        let presentsActiveCapture = voiceInputController.phase == .requestingPermission
            || voiceInputController.phase == .recording
        return SessionDictationCapability.isDictating(
            isTargetSession: voiceInputController.targetSessionID == session.id,
            isCapturing: presentsActiveCapture,
        )
    }

    func canDictate(in session: WorkspaceSession) -> Bool {
        let isTargetSession = voiceInputController.targetSessionID == session.id
        let canStopActiveCapture = isTargetSession
            && (voiceInputController.phase == .requestingPermission || voiceInputController.phase == .recording)
        let canRetryFailedCapture = isTargetSession && voiceInputController.phase == .failed

        return SessionDictationCapability.canDictate(
            voiceInputAvailable: voiceInputController.isAvailable,
            isPrimaryWindow: isPrimaryWindow,
            isRuntimeInteractive: runtimeStore.runtime(for: session.id)?.lifecycle.state.isInteractive == true,
            hasActiveVoiceInput: voiceInputController.phase != .idle,
            isTargetSession: isTargetSession,
            canStopActiveCapture: canStopActiveCapture,
            canRetryFailedCapture: canRetryFailedCapture,
        )
    }

    func requestVoiceInput(for session: WorkspaceSession) {
        guard requirePrimaryWindow() else { return }
        if voiceInputController.targetSessionID == session.id,
           voiceInputController.phase != .idle {
            switch voiceInputController.phase {
            case .requestingPermission:
                voiceInputController.cancel()
            case .recording:
                voiceInputController.stop(deliveryAction: .insert)
            case .processing, .preview:
                break
            case .failed:
                retryVoiceInput()
            case .idle:
                break
            }
            return
        } else if voiceInputController.phase != .idle {
            showSessionErrorMessage(String(
                localized: "Beende zuerst das laufende Diktat für die andere Session.",
                bundle: .main,
            ))
            return
        }
        guard let runtime = runtimeStore.runtime(for: session.id),
              runtime.lifecycle.state.isInteractive
        else {
            showSessionErrorMessage(String(
                localized: "Diktat benötigt eine laufende, interaktive Terminalsession.",
                bundle: .main,
            ))
            return
        }
        Task {
            await voiceInputController.start(
                for: session.id,
                localeIdentifier: persistedVoiceLocaleIdentifier,
                recognitionContext: voiceRecognitionContext(for: session),
            )
        }
    }

    func requestVoiceInputForActiveSession() {
        guard let session = activeCommandSession else { return }
        requestVoiceInput(for: session)
    }

    func retryVoiceInput() {
        guard let session = voiceInputTargetSession ?? activeCommandSession else { return }
        Task {
            await voiceInputController.start(
                for: session.id,
                localeIdentifier: persistedVoiceLocaleIdentifier,
                recognitionContext: voiceRecognitionContext(for: session),
            )
        }
    }

    /// Dictation for the orchestrator chat: the transcript lands in the chat composer, not a terminal.
    func startOrchestratorDictation() {
        startDraftDictation(.orchestratorChat)
    }

    /// Dictation for one composer's own draft (lead chat, session chat, answer fields).
    var composerDictation: ComposerDictation {
        ComposerDictation(controller: voiceInputController) { startDraftDictation(.composerDraft($0)) }
    }

    private func startDraftDictation(_ target: VoiceInputTarget) {
        guard requirePrimaryWindow() else { return }
        let phase = voiceInputController.phase
        guard phase == .idle || (voiceInputController.target == target && phase == .failed) else {
            showSessionErrorMessage(String(localized: "Beende zuerst das laufende Diktat.", bundle: .main))
            return
        }
        let projects = Set(workspaceSessions.map(\.project)).sorted()
        Task {
            await voiceInputController.start(
                target: target,
                localeIdentifier: persistedVoiceLocaleIdentifier,
                recognitionContext: VoiceInputRecognitionContext(
                    projectName: "Terminal Cockpit",
                    customTerms: projects + VoiceInputCustomVocabulary.terms(from: voiceCustomTerms),
                    prefersPreciseLocalTranscription: LiveDictationPolicy.transcribesAgain(
                        precise: usesPreciseLocalTranscription, liveTextVisible: true,
                    ),
                ),
            )
        }
    }

    func selectVoiceLocale(_ identifier: String) {
        preferredVoiceLocaleIdentifier = identifier
        voiceInputController.selectLocale(identifier)
    }

    func stopVoiceInput(deliveryAction: VoiceInputController.DeliveryAction) {
        voiceInputController.stop(deliveryAction: deliveryAction)
    }

    func cancelVoiceInput() {
        voiceInputController.cancel()
    }

    func deliverVoiceTranscript(_ pending: VoiceInputController.PendingDelivery) {
        guard let runtime = runtimeStore.runtime(for: pending.sessionID)
        else {
            voiceInputController.cancel()
            showSessionErrorMessage(String(
                localized: "Die Zielsession des Diktats ist nicht mehr verfügbar.",
                bundle: .main,
            ))
            return
        }
        do {
            try runtime.lifecycle.send(deliveryPayload(for: pending))
            _ = voiceInputController.consumePendingDelivery(id: pending.id)
            runtime.lifecycle.focus()
            if let fallbackMessage = pending.fallbackMessage {
                projectNotice = ProjectNotice(
                    title: String(localized: "Lokaler Fallback verwendet", bundle: .main),
                    message: fallbackMessage,
                )
            }
        } catch {
            voiceInputController.cancel()
            showSessionError(error)
        }
    }

    private var persistedVoiceLocaleIdentifier: String? {
        preferredVoiceLocaleIdentifier.isEmpty ? nil : preferredVoiceLocaleIdentifier
    }

    private func voiceRecognitionContext(for session: WorkspaceSession) -> VoiceInputRecognitionContext {
        let project = projectController.projects.first { $0.id == session.projectID }
        return VoiceInputRecognitionContext(
            projectName: project?.name ?? session.project,
            projectRootPath: project?.canonicalPath,
            workingDirectoryPath: session.path,
            customTerms: VoiceInputCustomVocabulary.terms(from: voiceCustomTerms),
            prefersPreciseLocalTranscription: LiveDictationPolicy.transcribesAgain(
                precise: usesPreciseLocalTranscription, liveTextVisible: typesDictationLive,
            ),
        )
    }
}

enum VoiceInputTerminalDelivery {
    static func payload(for delivery: VoiceInputController.PendingDelivery) -> Data {
        var payload = Data(delivery.transcript.utf8)
        if delivery.action == .send {
            payload.append(0x0D)
        }
        return payload
    }
}
