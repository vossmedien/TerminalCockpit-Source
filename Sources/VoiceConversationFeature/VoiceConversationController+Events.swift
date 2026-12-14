import Foundation
import VoiceConversationAPI

extension VoiceConversationController {
    func receive(_ event: VoiceLiveEvent) {
        switch event {
        case let .ready(id):
            sessionID = id
            updatePhase()
        case let .audio(data): play(data)
        case let .transcript(role, delta, start, end):
            appendTranscript(role: role, delta: delta, start: start, end: end)
        case let .delegation(id, offset): acceptDelegation(id: id, offset: offset)
        case let .usage(seconds, final):
            usageSeconds = max(usageSeconds, seconds)
            usageFinal = final
        case .closed:
            sessionID = nil
            if phase != .closing {
                Task { await stop() }
            }
        case let .failed(message):
            if phase != .closing {
                Task { await stop(reason: message) }
            }
        }
    }

    private func play(_ data: Data) {
        guard phase != .closing else { return }
        // After an interruption the provider still streams the rest of that answer: each of its
        // packets extends the lock, so only a new answer after a pause or the user's voice ends it.
        guard Date() >= suppressPlaybackUntil else {
            suppressPlaybackUntil = Date().addingTimeInterval(Self.interruptedAnswerGap)
            return
        }
        do { try audio.play(data) }
        catch { Task { await stop(reason: VoiceConversationFailure.audioUnavailable.localizedDescription) } }
    }

    private func acceptDelegation(id: String, offset: Int) {
        guard phase != .closing, seenEvents.insert(id).inserted else { return }
        let epoch = generation
        Task {
            // Transcript events and delegation metadata travel independently; allow the matching
            // transcript to arrive, then use its provider timeline, never wall-clock ordering.
            try? await Task.sleep(for: .milliseconds(350))
            guard generation == epoch, sessionID != nil else { return }
            let fragments = transcriptFragments.filter { $0.end > delegatedThroughMS && $0.start <= offset }
            let text = fragments.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                try? await transport.sendContext(
                    "Bitte wiederhole die Frage; es liegt kein eindeutiger Sprachtext vor.",
                    delegationID: id,
                    speak: true,
                )
                return
            }
            delegatedThroughMS = fragments.map(\.end).max() ?? offset
            await dispatch(text, delegationID: id)
        }
    }

    func appendTranscript(role: VoiceConversationMessage.Role, delta: String, start: Int, end: Int) {
        guard phase != .closing, !delta.isEmpty else { return }
        lastActivity = Date()
        if role == .assistant, let id = speakingInto,
           let index = record.messages.lastIndex(where: { $0.id == id }) {
            // One result, one bubble: the spoken short version becomes its subtitle.
            record.messages[index].spoken = String(((record.messages[index].spoken ?? "") + delta).prefix(1000))
            scheduleHistorySave()
            return
        }
        if role == .user {
            speakingInto = nil
            suppressPlaybackUntil = .distantPast
            awaitingVoiceResponse = true
            mergeBackchannel()
            if currentRole != .user, playbackActive {
                markInterrupted()
            }
            transcriptFragments.append((start, end, delta))
            transcriptFragments = Array(transcriptFragments.suffix(1000))
        }
        if currentRole == role, let index = record.messages.indices.last {
            record.messages[index].text += delta
        } else {
            let id = UUID()
            if role == .user {
                turnID = id
            }
            record.messages.append(.init(id: id, role: role, text: delta))
            currentRole = role
            if role == .assistant {
                assistantStartedAt = Date()
            }
        }
        record.messages = Array(record.messages.suffix(80))
        scheduleHistorySave()
    }

    /// A short "mhm" of the assistant while the user pauses split one spoken turn into two bubbles:
    /// under three words and 1.5 s, it goes and the user's turn continues.
    private func mergeBackchannel() {
        let messages = record.messages
        guard currentRole == .assistant, messages.count >= 2, let last = messages.last,
              last.role == .assistant, messages[messages.count - 2].role == .user,
              Date().timeIntervalSince(assistantStartedAt) < 1.5,
              last.text.split(whereSeparator: \.isWhitespace).count < 3 else { return }
        record.messages.removeLast()
        currentRole = .user
    }

    func markInterrupted() {
        guard let index = record.messages.lastIndex(where: { $0.role == .assistant }) else { return }
        record.messages[index].interrupted = true
        history.save(record)
    }

    func dispatch(_ text: String, delegationID: String?) async {
        guard text.count <= 4000 else {
            try? await transport.sendContext(
                "Der Sprachauftrag ist zu lang. Bitte teile ihn auf.",
                delegationID: delegationID,
                speak: true,
            )
            return
        }
        let request = VoiceBackendRequest(
            conversationID: record.conversationID, turnID: turnID, targetSessionID: targetSessionID, text: text,
        )
        let epoch = generation
        record.requests.append(request)
        history.save(record)
        pendingCount += 1
        if waitingSince == nil {
            waitingSince = Date()
        }
        updatePhase()
        let reply = await backend(request)
        pendingCount -= 1
        guard record.conversationID == request.conversationID else { updatePhase(); return }
        guard reply.matches(request) else {
            record.replies.append(.init(
                request: request,
                status: .failed,
                text: "Antwort gehört zu einem anderen Auftrag.",
            ))
            history.save(record)
            updatePhase()
            return
        }
        recordReply(reply)
        guard generation == epoch, sessionID != nil else { return }
        await speakReply(reply, delegationID: delegationID)
    }

    private func recordReply(_ reply: VoiceBackendReply) {
        record.replies.append(reply)
        // Keep the exact verified result visible even if the audio session was closed meanwhile.
        let message = VoiceConversationMessage(role: .assistant, text: reply.text)
        record.messages.append(message)
        speakingInto = message.id
        currentRole = nil
        record = record.bounded
        history.save(record)
        updatePhase()
    }

    private func speakReply(_ reply: VoiceBackendReply, delegationID: String?) async {
        let spoken = VoiceSpokenReply.short(reply.text)
        do {
            for part in VoiceSpokenReply.context(status: reply.status.rawValue, text: reply.text) {
                try await transport.sendContext(part, delegationID: delegationID, speak: false)
            }
            guard !spoken.isEmpty else { return }
            try await transport.sendContext(spoken, delegationID: delegationID, speak: true)
        } catch { await stop(reason: VoiceConversationFailure.connectionLost.localizedDescription) }
    }
}
