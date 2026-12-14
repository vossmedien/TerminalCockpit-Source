import CompanionAPI
import Foundation
import UserNotifications

extension CompanionCommands {
    static let deliveriesKey = "companion.tracked-deliveries"
    /// A delivered or settled command stays visible this long, so the user sees what happened.
    static let deliveredShown: TimeInterval = 4
    static let verdictDeadline: TimeInterval = 11 * 60

    func state(of delivery: TrackedDelivery, now: Date = Date()) -> DeliveryState {
        if uploading.contains(delivery.id) {
            return .sending
        }
        if let verdict = currentVerdict(of: delivery) {
            return state(of: verdict, delivery: delivery, now: now)
        }
        if delivery.uploadNeverStarted == true {
            return .failed(String(localized: "Nicht gesendet – Mac-Status nicht aktuell"), retryable: true)
        }
        if delivery.uploadFailed {
            return .unclear(String(localized: "Übermittlung nicht bestätigt; ursprünglichen Auftrag am Mac prüfen"))
        }
        if delivery.uploadPending == true {
            // The live task is gone, so a restart cannot establish whether iCloud accepted it.
            return .unclear(String(localized: "Übermittlung unklar – bitte Status am Mac prüfen"))
        }
        // The Mac may type an answer for up to ten minutes; after that, or while the Mac is offline,
        // the phone says it does not know rather than calling it failed or still waiting.
        if now > delivery.command.createdAt.addingTimeInterval(Self.verdictDeadline) {
            return .unclear(String(localized: "Der Mac hat nichts zurückgemeldet. Bitte am Mac prüfen."))
        }
        if !sync.isMacOnline(now: now), now > delivery.command.createdAt.addingTimeInterval(60) {
            return .unclear(String(localized: "Der Mac-Status ist nicht aktuell; ob es ankam, ist offen."))
        }
        if let question = openQuestion(of: delivery), question.isDelivering == true {
            return .waitingForInput
        }
        return .sent
    }

    static func verdict(_ result: CompanionCommandResult) -> TrackedDelivery.Verdict {
        .init(
            executed: result.outcome == .executed, reason: result.reason, detail: result.detail,
            waiting: result.waitsForFreeInput == true ? true : nil,
            receipt: result.receipt, targetBinding: result.targetBinding,
        )
    }

    /// The kept verdict, unless it only said "wartet": then the Mac's newer result, once it came.
    func currentVerdict(of delivery: TrackedDelivery) -> TrackedDelivery.Verdict? {
        if let kept = delivery.verdict, kept.targetBinding == delivery.command.targetBinding,
           !kept.awaitsReconciliation {
            return kept
        }
        let preserves = delivery.verdict?.receipt.map { previous in
            sync.results[delivery.id]?.receipt?.preservesIdentity(of: previous) == true
        } ?? true
        if let result = sync.results[delivery.id], preserves, result.matches(delivery.command),
           delivery.verdict?.isRestartUnknown != true || (
               result.receipt?.intentID == delivery.id.uuidString && result.receipt?.nativeReceiptID?.isEmpty == false
           ) {
            return Self.verdict(result)
        }
        return delivery.verdict?.targetBinding == delivery.command.targetBinding ? delivery.verdict : nil
    }

    private func state(of verdict: TrackedDelivery.Verdict, delivery: TrackedDelivery, now: Date) -> DeliveryState {
        if verdict.waiting == true {
            // Queued on the Mac: no error and no retry, which would type it twice. The Mac reports
            // within a day; without that report (Mac off, result gone) it would wait for good.
            guard now < delivery.command.createdAt.addingTimeInterval(CompanionCommandResult.retention) else {
                return .unclear(String(localized: """
                Wartete einen Tag auf freie Eingabe; ob die Nachricht ankam, ist offen. Bitte am Mac prüfen.
                """))
            }
            return .waitingForInput
        }
        if let receipt = verdict.receipt, receipt.isUnresolved {
            if receipt.phase == "unknown" || !receipt.hasNativeDeliveryEvidence {
                return .unclear(receipt.waitReason ?? String(localized: "Native Wirkung noch nicht bestätigt"))
            }
        }
        if verdict.executed {
            return .delivered
        }
        let text = verdict.detail ?? verdict.reason?.label ?? String(localized: "Abgelehnt")
        let answersQuestion = delivery.command.questionID != nil
        switch verdict.reason {
        case .alreadyProcessed:
            // For an answer: answered, closed or an earlier answer is on its way. For an
            // instruction: the Mac could not confirm it arrived.
            return answersQuestion ? .alreadyHandled(text) : .unclear(text)
        case .expired:
            return .failed(text, retryable: true)
        case .failed where verdict.detail == nil && !answersQuestion:
            // A Mac before this change (or one restarted mid-delivery) reports an unclear delivery as
            // a bare failure; sending the instruction again could type it twice.
            return .unclear(String(localized: "Der Mac hat die Zustellung nicht bestätigt. Bitte am Mac prüfen."))
        case .failed:
            return .failed(text, retryable: false)
        default:
            return .failed(text, retryable: false)
        }
    }

    /// The question this delivery answered, while that very instance is still open on the Mac.
    func openQuestion(of delivery: TrackedDelivery) -> CompanionQuestion? {
        guard let id = delivery.command.questionID, let question = sync.questions[id] else { return nil }
        guard let askedAt = delivery.questionAskedAt else { return question }
        return question.askedAt == askedAt ? question : nil
    }

    /// Retry only where it cannot deliver twice: a failure the Mac reported (or an upload that never
    /// left), once, and for an answer only while its question is still the same open one.
    func canRetry(_ delivery: TrackedDelivery) -> Bool {
        if delivery.command.action == .startSession {
            // A task-first command may only retry before any upload or Mac verdict. Reusing this exact
            // native request ID lets the Mac deduplicate it; a fresh ID could create a second session.
            return !delivery.dismissed && delivery.uploadFailed && delivery.verdict == nil
                && sync.results[delivery.id] == nil && Date() < delivery.command.expiresAt.addingTimeInterval(-30)
        }
        guard !delivery.dismissed, case .failed(_, retryable: true) = state(of: delivery),
              retriesWholly(delivery),
              delivery.command.targetBinding == nil || delivery.command.targetBinding?.isCurrent() == true,
              !delivery.command.action.requiresBinding else { return false }
        return delivery.command.questionID == nil || openQuestion(of: delivery) != nil
    }

    /// What the banner shows: everything open, failed or unclear, and what just settled. A failed
    /// answer whose question the Mac closed meanwhile has nothing left to do.
    func visibleDeliveries(now: Date = Date()) -> [TrackedDelivery] {
        deliveries.filter { delivery in
            guard !delivery.dismissed else { return false }
            switch state(of: delivery, now: now) {
            case .delivered, .alreadyHandled:
                return now.timeIntervalSince(delivery.settledAt ?? now) < Self.deliveredShown
            case .failed:
                return delivery.uploadNeverStarted == true || delivery.command.questionID == nil
                    || openQuestion(of: delivery) != nil
            default:
                return true
            }
        }
    }

    /// The delivery a question's card shows: one on its way or failed before one merely settled,
    /// so a refused second answer never hides the first one's failure.
    func delivery(for question: CompanionQuestion) -> TrackedDelivery? {
        let own = deliveries.filter {
            $0.command.questionID == question.questionID && !$0.dismissed
                && ($0.questionAskedAt == nil || $0.questionAskedAt == question.askedAt)
        }
        return own.last { state(of: $0).isOpen || state(of: $0).isFailure || state(of: $0).isUnclear } ?? own.last
    }

    /// A tick on a multi-select page leaves the page open for more ticks and "Weiter".
    func isTick(_ delivery: TrackedDelivery, on question: CompanionQuestion?) -> Bool {
        guard delivery.command.action == .chooseOption,
              let number = delivery.command.text?.components(separatedBy: CompanionQuestion.pageSeparator).first
              .flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) else { return false }
        return question?.choices?.first { $0.number == number }?.label.hasPrefix("[") == true
    }

    /// The Mac confirmed an answer to this very question and page: it is done here at once, the
    /// Mac's mirror follows within seconds. An older answer to an earlier instance does not count.
    func isAnswered(_ question: CompanionQuestion) -> Bool {
        guard let delivery = delivery(for: question), delivery.verdict?.executed == true,
              question.askedAt <= delivery.command.createdAt, !isTick(delivery, on: question) else { return false }
        if delivery.command.action == .chooseOption {
            // A dialog's next page arrives under the same question; only the chosen page is done.
            let page = delivery.command.text?.components(separatedBy: CompanionQuestion.pageSeparator)
                .dropFirst().first
            return page == question.pageKey
        }
        return delivery.command.pageKey == question.pageKey
    }

    /// What "Jetzt" lists: open, not put off or marked done here, not just answered. The hidden marks
    /// and the quiet inbox events are read once for the list: read per question they cost a sort of
    /// the whole inbox and three reads of the defaults each, on every pass of every view that asks.
    func openQuestions(now: Date = Date()) -> [CompanionQuestion] {
        _ = hiddenRevision // Hiding lives in UserDefaults; this makes the lists follow at once.
        let hidden = CompanionSnoozes.hidden(now: now)
        let quiet = sync.quietOpenQuestionIDs
        return sync.sortedQuestions.filter { question in
            guard !quiet.contains(question.questionID), !hidden.hides(question), !isAnswered(question) else {
                return false
            }
            // If the mirrored inbox event already settled or archived this exact question, drop the
            // stale alert card instead of showing a contradictory Ja/Nein prompt until orphan sweep (TC#320).
            if let eventID = question.inboxEventID, let event = sync.inbox[eventID],
               event.isSourceResolved || event.suppressesAttention(at: now) {
                return false
            }
            return true
        }
    }

    /// "Später" for half an hour, or "Erledigt" for this instance of the question.
    func hide(_ question: CompanionQuestion, done: Bool) {
        if done {
            CompanionSnoozes.markDone(question)
        } else {
            CompanionSnoozes.snooze(question.questionID)
        }
        hiddenRevision += 1
    }

    var hasOpenDeliveries: Bool {
        deliveries.contains { !$0.dismissed && state(of: $0).isOpen }
    }

    func markUpload(_ id: UUID, failed: Bool) {
        guard let index = deliveries.firstIndex(where: { $0.id == id }) else { return }
        deliveries[index].uploadFailed = failed
        deliveries[index].uploadPending = false
        saveDeliveries()
    }

    func dismissDelivery(_ id: UUID) {
        guard let index = deliveries.firstIndex(where: { $0.id == id }) else { return }
        deliveries[index].dismissed = true
        saveDeliveries()
        Task { await Self.clearUnsentNotice(for: id) }
    }

    /// Sends a failed command again under a new ID, so the Mac never mistakes it for the first;
    /// only an upload that never left keeps its ID, and the Mac runs that ID at most once. The old
    /// entry is closed before the first await, so a second tap finds nothing to retry.
    func retryDelivery(_ id: UUID, now: Date = Date()) async {
        guard let delivery = deliveries.first(where: { $0.id == id }), canRetry(delivery) else { return }
        let old = delivery.command
        let reuse = delivery.uploadFailed && delivery.verdict == nil && sync.results[id] == nil
            && now < old.expiresAt.addingTimeInterval(-30)
        dismissDelivery(id)
        var command = CompanionCommand(
            commandID: reuse ? old.commandID : UUID(), action: old.action, questionID: old.questionID,
            sessionID: old.sessionID, text: old.text, imageData: retainedPictures.picture(for: id),
            deviceName: old.deviceName,
            createdAt: reuse ? old.createdAt : now,
        )
        command.pageKey = old.pageKey
        command.sourceAccountID = old.sourceAccountID
        command.sourceThreadID = old.sourceThreadID
        command.summaryTarget = old.summaryTarget
        command.summaryRequestID = old.summaryRequestID
        command.targetBinding = old.targetBinding
        command.projectRequest = old.projectRequest
        command.newSessionProject = old.newSessionProject
        command.newSessionProvider = old.newSessionProvider
        command.newSessionAccountID = old.newSessionAccountID
        command.newSessionRequestID = old.action == .startSession ? command.commandID : old.newSessionRequestID
        command.inboxMutation = old.inboxMutation
        command.modelChange = old.modelChange
        command.repairRequest = old.repairRequest
        command.scheduleMutation = old.scheduleMutation
        await send(command, label: delivery.label, questionAskedAt: delivery.questionAskedAt)
    }

    /// One note per command that did not go out or was refused; it goes when the command is retried,
    /// delivered or closed.
    static func notifyUnsent(_ id: UUID, title: String, reason: String) async {
        let content = CompanionNotificationReconciliation.unsentContent(for: id, title: title, reason: reason)
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: unsentIdentifier(id), content: content, trigger: nil),
        )
    }

    static func clearUnsentNotice(for id: UUID) async {
        let center = UNUserNotificationCenter.current()
        let identifiers = [unsentIdentifier(id)]
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    static func unsentIdentifier(_ id: UUID) -> String {
        "unsent.\(id.uuidString)"
    }
}
