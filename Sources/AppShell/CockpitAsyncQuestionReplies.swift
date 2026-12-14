import CodexAPI
import CoreDomain
import Foundation

extension CockpitRootView {
    static let asyncQuestionReplyScope = "codex-async-question-reply"

    func installAsyncQuestionReplies() {
        configureNativeInstructionAuthorization(namespace: Self.asyncQuestionReplyScope) { receipt in
            await asyncQuestionReplyReadiness(receipt)
        }
        configureNativeInstructionAcceptance(namespace: Self.asyncQuestionReplyScope) { receipt in
            await confirmedAsyncQuestionReply(receipt)
        }
    }

    /// This scope is sent only by an explicit answer's native reply below. A recovered queue
    /// record never acquires send authority from history or from a later connection.
    private func asyncQuestionReplyReadiness(_ receipt: NativeInstructionReceipt) async -> NativeInstructionReadiness {
        guard receipt.authorizationScope == Self.asyncQuestionReplyScope,
              let occurrenceID = receipt.authorizationID, let sessionCommands,
              let session = windowRegistry.hotSession(for: receipt.target.sessionID),
              session.accountID == receipt.target.accountID, session.projectID == receipt.target.projectID,
              session.providerDescriptor.supportsCodexGoalProtocol,
              let threadID = session.threadID, threadID == receipt.target.threadID
        else { return .reject(CockpitQuestionDelivery.questionChangedText) }
        do {
            guard let snapshot = try await sessionCommands.nativeWaitingSnapshot(
                accountID: session.accountID, threadID: threadID,
            ), snapshot.threadID == threadID,
            let current = windowRegistry.hotSession(for: session.id),
            current.accountID == session.accountID, current.projectID == session.projectID,
            current.threadID == threadID, current.effectiveHistoryAccountID == session.effectiveHistoryAccountID,
            current.providerDescriptor.supportsCodexGoalProtocol else {
                return .wait(UserInstructionOutcome.acceptanceDetail)
            }
            switch CodexAsyncQuestionObservationPolicy.replyEvidence(
                occurrenceID: occurrenceID, threadID: threadID, snapshot: snapshot,
                now: Date(), maximumAge: CockpitNativeQuestions.freshness,
            ) {
            case .resolved: return .reject(CockpitQuestionDelivery.questionChangedText)
            case .unverified: return .wait(UserInstructionOutcome.acceptanceDetail)
            }
        } catch { return .wait(UserInstructionOutcome.acceptanceDetail) }
    }

    /// The exact occurrence's reply: the user's, the lead's from the inbox or the YOLO chain's after the
    /// lead's grace (#166, #160). Who may answer is decided before; the reply is bound to its question item.
    func deliverAsyncQuestionAnswer(
        _ question: CockpitQuestion, text: String, actionID: UUID,
        execution: CockpitCompanionExecution? = nil,
    ) async -> Bool {
        guard execution?.isCurrent ?? true, sessionCommands != nil,
              case .codexAsync = question.route, let occurrenceID = question.occurrenceID,
              let session = windowRegistry.hotSession(for: question.sessionID),
              session.providerDescriptor.supportsCodexGoalProtocol, session.threadID != nil else { return false }
        let journal = NativeInstructionJournal.shared
        let scope = Self.asyncQuestionReplyScope
        let intentID = scope + "|" + session.accountID.rawValue.uuidString + "|"
            + session.id.rawValue.uuidString + "|" + occurrenceID
        do {
            return try await sendLiveAsyncQuestionAnswer(
                question, session: session, text: text, actionID: actionID, intentID: intentID, execution: execution,
            )
        } catch {
            if journal.records[intentID]?.receipt.phase == .sending {
                _ = try? await journal.transition(
                    intentID,
                    to: .unknown,
                    detail: UserInstructionOutcome.acceptanceDetail,
                )
            }
            CockpitQuestionDelivery.note(actionID, UserInstructionOutcome.acceptanceDetail, .handled)
            return false
        }
    }

    private func sendLiveAsyncQuestionAnswer(
        _ question: CockpitQuestion, session: WorkspaceSession, text: String, actionID: UUID,
        intentID: String, execution: CockpitCompanionExecution?,
    ) async throws -> Bool {
        guard let sessionCommands, let threadID = session.threadID,
              let occurrenceID = question.occurrenceID, case let .codexAsync(itemID) = question.route else {
            throw SessionInputNotWanted()
        }
        let permit = try CockpitScopeStopLatch.shared.requireWorkAllowed(
            session: session.id,
            project: session.projectID,
        )
        try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
        let target = await nativeInstructionTarget(session)
        guard target.runtimeRevision != nil,
              let snapshot = try await sessionCommands.nativeWaitingSnapshot(
                  accountID: session.accountID,
                  threadID: threadID,
              ),
              let connectionID = snapshot.liveAsyncConnectionID,
              let occurrence = CodexAsyncQuestionObservationPolicy.liveQuestion(
                  occurrenceID: occurrenceID, threadID: threadID, snapshot: snapshot,
                  now: Date(), maximumAge: CockpitNativeQuestions.freshness,
              ), occurrence.questionItemID == itemID, let reply = occurrence.replyText(answer: text),
              let sending = try await claimLiveAsyncReply(
                  occurrence, reply: reply, target: target, actionID: actionID, intentID: intentID,
              ) else { return false }
        let accepted = try await sessionCommands.answerNativeAsyncQuestion(
            accountID: session.accountID, threadID: threadID, occurrenceID: occurrenceID,
            connectionID: connectionID, answer: text,
            authorize: {
                try await authorizeLiveAsyncReply(
                    session: session,
                    permit: permit,
                    sending: sending,
                    execution: execution,
                )
            },
        )
        try await recordLiveAsyncReplyResult(
            accepted, occurrence: occurrence, intentID: intentID, session: session, target: target,
        )
        await readNativeQuestion(session, commands: sessionCommands)
        return accepted
    }

    private func recordLiveAsyncReplyResult(
        _ accepted: Bool, occurrence: CodexAsyncQuestionOccurrence, intentID: String,
        session: WorkspaceSession, target: NativeInstructionTarget,
    ) async throws {
        try await NativeInstructionJournal.shared.transition(
            intentID, to: accepted ? .accepted : .unknown,
            detail: accepted ? nil : UserInstructionOutcome.acceptanceDetail,
            nativeTurnID: accepted ? occurrence.originatingTurnID : nil,
        )
        if !accepted, let snapshot = CockpitNativeQuestions.liveEntry(
            for: session, runtime: runtimeStore.runtime(for: session.id),
        )?.snapshot {
            // A commit can race the timeout while the journal is still sending. Recheck the
            // already received event after unknown becomes durable; never send again.
            reconcileAsyncQuestionClosures(target: target, snapshot: snapshot)
        }
    }

    private func claimLiveAsyncReply(
        _ occurrence: CodexAsyncQuestionOccurrence, reply: String, target: NativeInstructionTarget,
        actionID: UUID, intentID: String,
    ) async throws -> NativeInstructionReceipt? {
        var receipt = NativeInstructionReceipt(
            receiptID: actionID, intentID: intentID,
            payloadDigest: Self.nativeInstructionPayloadDigest(
                payloadIdentity: Self.asyncQuestionReplyScope,
                text: reply,
            ),
            target: target, queuedAt: Date(), updatedAt: Date(), phase: .waiting,
        )
        receipt.authorizationID = occurrence.occurrenceID
        receipt.authorizationScope = Self.asyncQuestionReplyScope
        let journal = NativeInstructionJournal.shared
        let claimed = try await journal.claim(.init(
            receipt: receipt, text: reply, senderIdentifier: SessionInputSender.user.rawValue,
        ))
        guard claimed.receipt.phase == .waiting else {
            CockpitQuestionDelivery.note(actionID, Self.asyncReplyClaimRefusal(claimed.receipt.phase), .handled)
            return nil
        }
        return try await journal.transition(
            intentID, to: .sending, observedThreadID: occurrence.threadID,
            baselineTurnIDs: [occurrence.originatingTurnID],
        )
    }

    /// Why an earlier attempt's journal record takes this one: only one on its way waits for it. One that
    /// stayed unclear or failed is final for the occurrence (its intent is single), so the answer is not held
    /// "on its way" while the question now stays open past its turn (#166 review); an inbox answer goes as a note.
    static func asyncReplyClaimRefusal(_ phase: NativeInstructionReceipt.Phase) -> String {
        [.sending, .submitted].contains(phase) ? CockpitQuestionDelivery.inFlightText
            : UserInstructionOutcome.acceptanceDetail
    }

    private func authorizeLiveAsyncReply(
        session: WorkspaceSession, permit: CockpitGlobalStopPermit, sending: NativeInstructionReceipt,
        execution: CockpitCompanionExecution?,
    ) async throws {
        try await execution?.authorize()
        let target = await nativeInstructionTarget(session)
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        try CockpitScopeStopLatch.shared.requireAllowed(session: session.id, project: session.projectID)
        try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
        guard execution?.isCurrent ?? true,
              NativeInstructionJournal.shared.records[sending.intentID]?.receipt == sending,
              let current = windowRegistry.hotSession(for: session.id),
              current.accountID == session.accountID, current.threadID == session.threadID,
              current.projectID == session.projectID, current.path == session.path,
              current.effectiveHistoryAccountID == session.effectiveHistoryAccountID,
              current.permissions == session.permissions,
              target == sending.target else { throw SessionInputNotWanted() }
    }
}
