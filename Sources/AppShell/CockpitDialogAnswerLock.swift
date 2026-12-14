import CockpitInboxFeature
import CoreDomain
import Foundation

/// One answer lock per question instance for every answer way (TC#220): the inbox's key (`textChoiceToken`,
/// `deliverInboxAnswer`) and the dialog's call, which stays the same across its pages; set only where words or
/// keys may have left without a confirmation.
extension CockpitRootView {
    func answerLockKeys(_ question: CockpitQuestion) -> [String] {
        let call = question.occurrenceID.map { question.sessionID.rawValue.uuidString + "|" + $0 }
        let keys = [textChoiceToken(question), call].compactMap(\.self)
        return keys.isEmpty ? [question.id] : keys
    }

    /// A lock held for `retryAfter` only, as long as a key or words may still be read late; the dialog then still
    /// open was not answered by them (TC#343: an inbox text left in the free-text row locked the dialog for good).
    /// A key without a time (set outside `lock`) holds until the process ends.
    func answerLocked(_ question: CockpitQuestion, now: Date = Date()) -> Bool {
        answerLockKeys(question).contains { key in
            guard DialogAnswerConfirmation.sentTexts.contains(key) else { return false }
            guard let at = DialogAnswerConfirmation.lockedAt[key] else { return true }
            return now.timeIntervalSince(at) < DialogAnswerConfirmation.retryAfter
        }
    }

    func lockAnswer(_ question: CockpitQuestion) {
        lockAnswer(keys: answerLockKeys(question))
    }

    func lockAnswer(keys: [String], now: Date = Date()) {
        DialogAnswerConfirmation.sentTexts.formUnion(keys)
        for key in keys {
            DialogAnswerConfirmation.lockedAt[key] = now
        }
    }

    /// The question a request without dialog id may still answer: the one open when it was put off (TC#220).
    static func deferralKey(_ question: CockpitQuestion) -> String {
        question.occurrenceID ?? question.id
    }

    /// A request put off without dialog id finds another question open now: it chooses nothing and says why.
    func deferralRefusal(
        _ request: SessionDialogAnswerRequest, question: CockpitQuestion, label: String, summary: String,
    ) -> DialogAnswerOutcome? {
        guard request.dialog == nil, let held = DialogAnswerConfirmation.deferredQuestions[request.id],
              !held.contains(Self.deferralKey(question)) else { return nil }
        let code = DialogAnswerConfirmation.idRequiredCode
        let why = "Ohne Dialog-ID nur die Frage, die beim Aufschub offen war; inzwischen ist eine neue offen, "
            + "nichts gewählt"
        return .init(applied: false, line: "\(code): \(label): \(why): \(summary)", reason: code)
    }

    /// Whether the walk may have pressed steps: nothing goes out from a tile whose terminal is not running, nor
    /// where the delivery refused before its walk; a walk that stopped (`dialogNotSubmittedText`) may have.
    func deliverWholeDialog(_ question: CockpitQuestion, text: String, token: String?) async -> (Bool, Bool) {
        if let deliver = DialogAnswerConfirmation.textDelivery {
            return await (deliver(question, text), true)
        }
        guard runtimeStore.runtime(for: question.sessionID)?.lifecycle.isRunning == true else { return (false, false) }
        let actionID = UUID()
        let delivered = await CockpitUserChannel.answeringAsAgent(question.sessionID) {
            await deliverQuestionConfirmed(
                question, text: text, recordAsUser: true, actionID: actionID, stillCurrent: { [self] in
                    openDialogToken(question.sessionID) == token
                },
            )
        }
        let walked = CockpitQuestionDelivery.take(actionID)?.text == Self.dialogNotSubmittedText
        return (delivered, !delivered && walked)
    }

    static func needsExplicitDialogID(
        _ question: CockpitQuestion, request: SessionDialogAnswerRequest, userTurnAt: Date?,
    ) -> Bool {
        guard request.dialog == nil else { return false }
        if let deferredQuestions = DialogAnswerConfirmation.deferredQuestions[request.id],
           deferredQuestions.contains(deferralKey(question)) {
            return userTurnAt.map { $0 > request.createdAt } ?? false
        }
        return question.askedAgain(after: request.createdAt, userTurnAt)
    }
}

extension DialogAnswerConfirmation {
    static func wholeDialogIDRequired(label: String, summary: String) -> DialogAnswerOutcome {
        let code = idRequiredCode
        let why = "Ohne Dialog-ID nur ein Dialog, der vor der Anfrage offen war; nichts gewählt"
        return .init(applied: false, line: "\(code): \(label): \(why): \(summary)", reason: code)
    }
}

/// An AskUserQuestion whose hook ended answers over keys only as ADR 0027's marked fallback (TC#405).
extension CockpitRootView {
    /// Names the key fallback in every reason of an attempt that went over keys for want of a waiting hook.
    nonisolated static func markedKeyFallback(_ attempt: InboxAnswerAttempt) -> InboxAnswerAttempt {
        switch attempt {
        case let .notReady(reason): .notReady(keyFallbackText + " " + reason)
        case let .stuck(reason): .stuck(keyFallbackText + " " + reason)
        case let .failed(reason): .failed(keyFallbackText + " " + reason)
        case .delivered, .kept, .questionClosed, .noteQueued: attempt
        }
    }

    nonisolated static let keyFallbackText = String(
        localized: """
        Tastenweg (Fallback): Für diesen Dialog wartet kein Fragen-Hook der Kachel mehr (er endet nach knapp \
        einer Stunde), die Antwort kann nur über die Tastatur in den Dialog.
        """,
        bundle: .main,
    )
}

/// The journal side of an answer sent as a note: its state, and its withdrawal once past `noteLimit` (TC#405).
extension CockpitRootView {
    static func inboxAnswerNoteState(
        _ intent: String, journal: NativeInstructionJournal = .shared,
    ) async -> CockpitInboxAnswerQueue.NoteState {
        // A journal that cannot be read now is asked again on the next pass; only a missing entry is final.
        let found: NativeInstructionRecord?
        do { found = try await journal.lookup(intent) } catch { return .pending }
        guard let record = found else {
            return .failed("Die Mitteilung steht nicht mehr im Eingabejournal der Session.")
        }
        return switch record.receipt.phase {
        case .accepted, .resultSubmitted, .verified: .delivered
        case .failed, .rejected: .failed(record.receipt.detail ?? "Die Session hat die Mitteilung abgelehnt.")
        case .unknown: .unconfirmed(record.receipt.detail ?? "Zustellung der Mitteilung nicht bestätigt.")
        case .waiting, .sending, .submitted: .pending
        }
    }

    /// A note past its limit (TC#405): withdrawn by compare-and-swap while it still waits in the journal, so it
    /// never goes out later; one that may already be under way is left unconfirmed, never sent again.
    static func expireInboxAnswerNote(
        _ intent: String, reason: String, journal: NativeInstructionJournal = .shared,
    ) async -> CockpitInboxAnswerQueue.NoteState {
        let found: NativeInstructionRecord?
        do { found = try await journal.lookup(intent) } catch { return .pending }
        guard let record = found else { return await inboxAnswerNoteState(intent, journal: journal) }
        switch record.receipt.phase {
        case .waiting:
            let withdrawn = try? await journal.transition(
                intent, to: .failed, detail: reason, expectedReceipt: record.receipt,
            )
            return withdrawn == nil ? await inboxAnswerNoteState(intent, journal: journal) : .failed(reason)
        case .sending, .submitted:
            return .unconfirmed(noteUnderWayText)
        default:
            return await inboxAnswerNoteState(intent, journal: journal)
        }
    }

    static let noteUnderWayText = String(
        localized: """
        Zustellung unklar: Die Mitteilung mit der Antwort ist seit über einer Stunde unterwegs, ihre Annahme nicht \
        bestätigt; sie kann noch ankommen. Bitte in der Session nachsehen statt erneut zu senden.
        """,
        bundle: .main,
    )
}
