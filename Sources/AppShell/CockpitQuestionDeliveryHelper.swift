import CodexAPI
import CompanionAPI
import CoreDomain
import CoreFoundation
import Foundation

/// Transport completion is not native acceptance and never resolves a question.
@MainActor
enum CockpitQuestionChoiceSending {
    static func send(
        _ bytes: Data, isCurrent: () -> Bool, submit: (Data) throws -> Void,
    ) -> Bool {
        guard isCurrent() else { return false }
        do { try submit(bytes); return true } catch { return false }
    }
}

/// The async tool accepts steering replies in its existing turn. Only this exact scoped intent
/// may consider that turn; normal instructions retain their new-turn and since-send guards.
@MainActor
enum CockpitAsyncQuestionAcceptanceBinding {
    static func committedLiveTurn(
        record: NativeInstructionRecord, current: NativeInstructionTarget,
        snapshot: CodexNativeWaitingSnapshot, now: Date = Date(),
    ) -> String? {
        guard let occurrenceID = record.receipt.authorizationID,
              snapshot.liveAsyncConnectionID != nil,
              snapshot.resolvedLiveAsyncOccurrenceIDs.contains(occurrenceID),
              snapshot.resolvedLiveAsyncReplyTexts[occurrenceID] == record.text else { return nil }
        return originatingTurn(record: record, current: current, snapshot: snapshot, now: now)
    }

    static func originatingTurn(
        record: NativeInstructionRecord, current: NativeInstructionTarget,
        snapshot: CodexNativeWaitingSnapshot, now: Date = Date(),
    ) -> String? {
        let receipt = record.receipt
        let scope = CockpitRootView.asyncQuestionReplyScope
        guard receipt.authorizationScope == scope, let occurrenceID = receipt.authorizationID,
              [.sending, .submitted, .unknown].contains(receipt.phase),
              let sendingAt = receipt.sendingAt, sendingAt <= now,
              receipt.target == current, current.engineIdentifier == "codex", current.runtimeRevision != nil,
              let threadID = current.threadID, snapshot.threadID == threadID,
              now.timeIntervalSince(snapshot.capturedAt) >= 0,
              now.timeIntervalSince(snapshot.capturedAt) <= CockpitNativeQuestions.freshness,
              snapshot.resolvedAsyncOccurrenceIDs.contains(occurrenceID),
              !snapshot.pendingAsyncQuestions.contains(where: { $0.occurrenceID == occurrenceID }),
              receipt.intentID == scope + "|" + current.accountID.rawValue.uuidString
              + "|" + current.sessionID.rawValue.uuidString + "|" + occurrenceID,
              receipt.payloadDigest == CockpitRootView.nativeInstructionPayloadDigest(
                  payloadIdentity: scope, text: record.text,
              ), let reply = replyIdentity(record.text),
              let baselines = receipt.baselineTurnIDs, !baselines.isEmpty, baselines.count <= 200
        else { return nil }
        return baselines.first { turnID in
            guard let occurrence = CodexAsyncQuestionOccurrence(
                threadID: threadID, originatingTurnID: turnID, toolCallID: reply.callID,
                questionIndex: reply.index, title: reply.title,
            ) else { return false }
            return occurrence.occurrenceID == occurrenceID && occurrence.replyText(answer: reply.answer) == record.text
        }
    }

    private static func replyIdentity(_ text: String) -> (callID: String, index: Int, title: String, answer: String)? {
        let prefix = "<send_user_message_question_reply>\n"
        let suffix = "\n</send_user_message_question_reply>"
        guard text.utf8.count <= 256 * 1024, text.hasPrefix(prefix), text.hasSuffix(suffix),
              let data = String(text.dropFirst(prefix.count).dropLast(suffix.count)).data(using: .utf8),
              let replies = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]], replies.count == 1,
              let title = replies[0]["question"] as? String, let answer = replies[0]["answer"] as? String,
              let itemID = replies[0]["questionItemId"] as? String, itemID.utf8.count <= 16384,
              let identityData = itemID.data(using: .utf8),
              let identity = try? JSONSerialization.jsonObject(with: identityData) as? [Any], identity.count == 3,
              identity[0] as? String == CodexAsyncQuestionOccurrence.toolName,
              let callID = identity[1] as? String, let index = identity[2] as? NSNumber,
              CFGetTypeID(index) != CFBooleanGetTypeID(), (0 ..< 64).contains(index.intValue),
              index.doubleValue == Double(index.intValue) else { return nil }
        return (callID, index.intValue, title, answer)
    }
}

extension CockpitRootView {
    /// A late native commit settles only its existing uncertain intent. No queue delivery,
    /// steering, history replay, new worker, or Goal continuation is performed here.
    func reconcileAsyncQuestionClosures(target: NativeInstructionTarget, snapshot: CodexNativeWaitingSnapshot) {
        let journal = NativeInstructionJournal.shared
        for record in journal.records.values {
            let intentID = record.receipt.intentID
            guard [.submitted, .unknown].contains(record.receipt.phase),
                  !journal.reconciling.contains(intentID),
                  CockpitAsyncQuestionAcceptanceBinding.committedLiveTurn(
                      record: record, current: target, snapshot: snapshot,
                  ) != nil else { continue }
            journal.reconciling.insert(intentID)
            Task { @MainActor in
                defer { journal.reconciling.remove(intentID) }
                _ = await reconcileNativeInstruction(intentID)
            }
        }
    }

    func answerAsyncChoiceFromCompanion(
        _ command: CompanionCommand, question: CockpitQuestion, number: Int, page: String?,
    ) async -> CompanionCommandResult.Reason? {
        // Async options answer the exact native item, never the terminal's number keys.
        guard page == nil, number > 0, question.nativeOptions.indices.contains(number - 1) else { return .malformed }
        return await deliverQuestionConfirmed(
            question, text: question.nativeOptions[number - 1], recordAsUser: true, actionID: command.commandID,
        ) ? nil : verdict(for: command.commandID)
    }

    /// Read-only callback for configureNativeInstructionAcceptance. The Root-owned installation
    /// hook must bind it to asyncQuestionReplyScope; no acceptance or retry happens from construction.
    func confirmedAsyncQuestionReply(_ receipt: NativeInstructionReceipt) async -> (threadID: String, turnID: String)? {
        guard let record = NativeInstructionJournal.shared.records[receipt.intentID], record.receipt == receipt,
              let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }),
              let threadID = session.threadID else { return nil }
        let historyAccountID = session.effectiveHistoryAccountID
        let target = await nativeInstructionTarget(session)
        guard let entry = CockpitNativeQuestions.liveEntry(
            for: session, runtime: runtimeStore.runtime(for: session.id),
        ), entry.target == target,
        let origin = CockpitAsyncQuestionAcceptanceBinding.committedLiveTurn(
            record: record, current: target, snapshot: entry.snapshot,
        ), let current = workspaceSessions.first(where: { $0.id == session.id }),
        await nativeInstructionTarget(current) == target,
        let latest = workspaceSessions.first(where: { $0.id == session.id }),
        latest.effectiveHistoryAccountID == historyAccountID, latest.path == session.path,
        latest.permissions == session.permissions,
        let currentEntry = CockpitNativeQuestions.liveEntry(
            for: latest, runtime: runtimeStore.runtime(for: latest.id),
        ), currentEntry.target == target,
        currentEntry.snapshot.liveAsyncConnectionID == entry.snapshot.liveAsyncConnectionID,
        NativeInstructionJournal.shared.records[receipt.intentID] == record,
        CockpitAsyncQuestionAcceptanceBinding.committedLiveTurn(
            record: record, current: target, snapshot: currentEntry.snapshot,
        ) == origin else { return nil }
        return (threadID, origin)
    }
}
