import Foundation
import VoiceConversationAPI

public extension VoiceConversationController {
    func setMuted(_ value: Bool) async {
        guard sessionID != nil else { return }
        isMuted = value
        audio.setMuted(value)
        do { try await transport.setMuted(value) }
        catch { await stop(reason: VoiceConversationFailure.connectionLost.localizedDescription) }
        updatePhase()
    }

    internal static let interruptedAnswerGap: TimeInterval = 0.6

    func interruptSpeech() {
        awaitingVoiceResponse = false
        audio.interruptPlayback()
        markInterrupted()
        suppressPlaybackUntil = Date().addingTimeInterval(Self.interruptedAnswerGap)
        lastActivity = Date()
        Task { try? await transport.sendContext(
            "Die letzte Sprachausgabe wurde unterbrochen. Nicht abgespielter Text wurde nicht gehört. "
                + "Höre auf die Präzisierung.",
            delegationID: nil, speak: false,
        ) }
    }

    func sendText(_ text: String) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 4000, phase != .closing else { return }
        turnID = UUID()
        record.messages.append(.init(id: turnID, role: .user, text: text))
        currentRole = nil
        await dispatch(text, delegationID: nil)
    }

    internal func updatePhase() {
        if pendingCount == 0, !awaitingVoiceResponse, sessionID != nil || phase != .connecting {
            waitingSince = nil
        }
        guard sessionID != nil, phase != .closing else { return }
        let thinking = awaitingVoiceResponse && Date().timeIntervalSince(lastActivity) > VoicePhaseHold
            .silenceBeforeThinking
        if pendingCount > 0 || thinking, waitingSince == nil {
            waitingSince = Date()
        }
        phase = isMuted ? .muted : playbackActive ? .speaking
            : pendingCount > 0 ? .working : thinking ? .thinking : .listening
    }
}
