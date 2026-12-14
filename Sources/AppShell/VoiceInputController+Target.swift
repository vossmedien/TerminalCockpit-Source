import CoreDomain
import Foundation
import VoiceInputFeature

/// Where a dictation goes: a session's terminal, the chat with the orchestrator or one composer's own
/// draft (lead chat, session chat, answer fields). There is one microphone, so only one dictation runs
/// at a time.
enum VoiceInputTarget: Equatable {
    case session(SessionID)
    case orchestratorChat
    case composerDraft(UUID)
    case goalDraft(SessionID)
    case newSessionDraft(UUID)
}

extension VoiceInputController {
    func consumeNewSessionTranscript(for requestID: UUID) -> String? {
        guard target == .newSessionDraft(requestID), phase == .preview else { return nil }
        let transcript = VoiceTranscript.normalized(previewTranscript)
        cancel()
        return transcript.isEmpty ? nil : transcript
    }

    /// Goal dictation only fills an editable draft; it never enters the terminal delivery lane.
    func consumeGoalTranscript(for sessionID: SessionID) -> String? {
        guard target == .goalDraft(sessionID), phase == .preview else { return nil }
        let transcript = VoiceTranscript.normalized(previewTranscript)
        cancel()
        return transcript.isEmpty ? nil : transcript
    }

    var targetSessionID: SessionID? {
        if case let .session(sessionID) = target {
            sessionID
        } else {
            nil
        }
    }

    var isDictatingToOrchestrator: Bool {
        target == .orchestratorChat
    }

    func start(
        for sessionID: SessionID,
        localeIdentifier: String? = nil,
        preferredLanguages: [String] = Locale.preferredLanguages,
        recognitionContext: VoiceInputRecognitionContext = .localDefault,
    ) async {
        await start(
            target: .session(sessionID),
            localeIdentifier: localeIdentifier,
            preferredLanguages: preferredLanguages,
            recognitionContext: recognitionContext,
        )
    }

    /// The finished chat dictation and whether it should be sent right away; ends the dictation.
    func consumeOrchestratorTranscript() -> (text: String, sends: Bool)? {
        consumeDraftTranscript(for: .orchestratorChat)
    }

    /// The finished dictation for a draft target (the orchestrator chat or a composer) and whether it
    /// should be sent right away; ends the dictation. Nil for any other target.
    func consumeDraftTranscript(for draft: VoiceInputTarget) -> (text: String, sends: Bool)? {
        guard target == draft, phase == .preview else { return nil }
        let transcript = VoiceTranscript.normalized(previewTranscript)
        let sends = deliveryAction == .send
        cancel()
        return transcript.isEmpty ? nil : (transcript, sends)
    }
}
