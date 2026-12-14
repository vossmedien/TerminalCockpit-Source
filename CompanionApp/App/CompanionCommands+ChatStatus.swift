import CompanionAPI
import Foundation

extension CompanionCommands {
    func canRetry(_ entry: OutgoingChat, now: Date = Date()) -> Bool {
        guard entry.hasSupportedChatAction else { return false }
        if isClosedUnanswered(entry) {
            return true
        }
        // A receipt proves arrival; only a refusal leaves room for another try.
        guard sync.chat[entry.plannedCommandID] == nil, entry.receivedAt == nil,
              sync.receipts[entry.plannedCommandID].map({ $0.stage == .rejected }) ?? true else { return false }
        guard entry.targetBinding == nil || entry.targetBinding?.isCurrent(now: now) == true else { return false }
        guard entry.projectRequest == nil || entry.projectRequest?.isCurrent(now: now) == true else { return false }
        if isProvenUnarrived(entry, now: now) || neverLeftThePhone(entry) {
            return true
        }
        guard entry.projectRequest == nil else { return false }
        switch delivery(of: entry, now: now) {
        case .failed:
            guard let result = sync.results[entry.plannedCommandID] ?? entry.verdict,
                  entry.matches(result), result.outcome == .rejected else { return false }
            return [.expired, .notPermitted, .malformed, .targetGone].contains(result.reason)
        default: return false
        }
    }

    private func neverLeftThePhone(_ entry: OutgoingChat) -> Bool {
        entry.uploadError != nil && !entry.uploadUncertain && !entry.uploadInFlight && entry.commandID == nil
            && sync.results[entry.plannedCommandID] == nil && entry.verdict == nil
    }

    /// The command expired and a Mac heartbeat from after that shows no trace of it: the Mac refuses an
    /// expired command, so this upload can no longer take effect. The margin covers a mirror pause.
    func isProvenUnarrived(_ entry: OutgoingChat, now: Date) -> Bool {
        let settled = entry.plannedAt.addingTimeInterval(CompanionCommand.lifetime + 120)
        guard entry.uploadUncertain, !entry.uploadInFlight, now > settled, entry.receivedAt == nil,
              entry.verdict == nil, sync.results[entry.plannedCommandID] == nil,
              sync.chat[entry.plannedCommandID] == nil, sync.receipts[entry.plannedCommandID] == nil
        else { return false }
        return sync.heartbeat.map { $0.sentAt > settled && !$0.isStale(now: now) } == true
    }

    func canResendUnconfirmed(_ entry: OutgoingChat, now: Date) -> Bool {
        guard entry.uploadUncertain, !entry.uploadInFlight, entry.hasSupportedChatAction,
              entry.receivedAt == nil, entry.verdict == nil, sync.results[entry.plannedCommandID] == nil,
              sync.chat[entry.plannedCommandID] == nil, sync.receipts[entry.plannedCommandID] == nil,
              now < entry.plannedAt.addingTimeInterval(CompanionCommand.lifetime - 30) else { return false }
        return (entry.targetBinding == nil || entry.targetBinding?.isCurrent(now: now) == true)
            && (entry.projectRequest == nil || entry.projectRequest?.isCurrent(now: now) == true)
    }

    /// The Mac closed this global chat without an answer: nothing runs for it any more, so the words
    /// may go out again, as a new request. A repeat stays the user's own tap, never an automatism.
    private func isClosedUnanswered(_ entry: OutgoingChat) -> Bool {
        guard !entry.isProjectChat, !entry.uploadInFlight,
              let result = sync.results[entry.plannedCommandID] ?? entry.verdict, entry.matches(result),
              result.outcome == .rejected, result.reason == .failed else { return false }
        return latestAnswer(to: entry).map { $0.failed == true } ?? true
    }

    private func latestAnswer(to entry: OutgoingChat) -> CompanionChatMessage? {
        sync.chat.values.filter {
            $0.role == .coordinator && $0.inReplyTo == entry.plannedCommandID && entry.matches($0)
                && !$0.bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.max { $0.createdAt < $1.createdAt }
    }

    /// The Mac took the message and its answer is still plausible; after that the phone stops
    /// waiting (the Mac may have quit mid-answer) instead of polling forever.
    func isAwaitingAnswer(_ entry: OutgoingChat, now: Date = Date()) -> Bool {
        arrival(of: entry, now: now) == .received && now < answerDeadline(of: entry)
    }

    private func answerDeadline(of entry: OutgoingChat) -> Date {
        (entry.receivedAt ?? entry.plannedAt).addingTimeInterval(Self.answerDeadline)
    }

    private static let answerDeadline: TimeInterval = 10 * 60

    func outgoing(commandID: UUID) -> OutgoingChat? {
        outbox.first { $0.plannedCommandID == commandID }
    }

    /// What the user reads under their message. A message that stays unanswered past the deadline
    /// says so: on 31.10.2026 two messages sat 77 minutes behind a blocked queue reading "angekommen".
    func delivery(of entry: OutgoingChat, now: Date = Date()) -> ChatDelivery {
        let state = arrival(of: entry, now: now)
        guard state == .received, now >= answerDeadline(of: entry) else { return state }
        return .accepted(String(localized: "Noch keine Antwort – Orchestrator beschäftigt oder Mac nicht erreichbar"))
    }

    /// Read under the planned ID: an upload the phone saw fail may have reached the Mac anyway.
    private func arrival(of entry: OutgoingChat, now: Date) -> ChatDelivery {
        let id = entry.plannedCommandID
        if let answer = latestAnswer(to: entry) {
            guard answer.failed == true else { return .answered }
            // The reply right below says why; this line only states the outcome.
            return .failed([
                CompanionCommandResult.chatInterruptedDetail, CompanionCommandResult.chatEffectUnclearDetail,
            ].contains(answer.bodyText) ? String(localized: "Nicht beantwortet") : answer.bodyText)
        }
        if let reported = reported(entry) {
            return reported
        }
        // The Mac files the message under the command's ID as soon as it takes it.
        if sync.chat[id].map(entry.matches) == true || entry.receivedAt != nil {
            if entry.isProjectChat {
                return .accepted(String(localized: "Beim Mac angekommen · noch nicht bei der Session"))
            }
            return .received
        }
        if entry.uploadUncertain {
            if isProvenUnarrived(entry, now: now) {
                return .failed(String(localized: "Nicht angekommen"))
            }
            return .unclear(String(localized: "Übermittlung unklar – bitte Status am Mac prüfen"))
        }
        if let error = entry.uploadError {
            return .failed(error)
        }
        guard entry.commandID != nil else { return .sending }
        // Expiry without a receipt is uncertain, not proof that the Mac never took the command.
        if now > entry.plannedAt.addingTimeInterval(CompanionCommand.lifetime + 60) {
            return .unclear(String(localized: "Der Mac hat nichts zurückgemeldet. Bitte am Mac prüfen."))
        }
        return .sent
    }

    /// The Mac's result, or before it its receipt, which comes sooner (TC#59).
    private func reported(_ entry: OutgoingChat) -> ChatDelivery? {
        let id = entry.plannedCommandID
        if let result = sync.results[id] ?? entry.verdict, entry.matches(result) {
            return chatDelivery(result, entry: entry)
        }
        return sync.receipts[id].map { Self.chatDelivery($0, isProjectChat: entry.isProjectChat) }
    }

    private func chatDelivery(_ result: CompanionCommandResult, entry: OutgoingChat) -> ChatDelivery {
        if result.waitsForFreeInput == true || result.receipt?.phase == "waiting" {
            return .accepted(result.detail ?? result.receipt?
                .waitReason ?? String(localized: "Wartet auf freie Eingabe"))
        }
        if result.reason == .alreadyProcessed || result.receipt?.phase == "unknown" {
            return .unclear(result.detail ?? String(localized: "Originalausgang unklar – Status am Mac prüfen"))
        }
        if result.outcome == .rejected {
            if let detail = result.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
                return .failed(detail)
            }
            return .failed(result.reason?.label ?? String(localized: "Abgelehnt"))
        }
        guard entry.isProjectChat else { return .received }
        guard let receipt = result.receipt else {
            return .accepted(entry.isLeadMessage == true
                ? String(localized: "Beim Lead angekommen; seine Antwort steht am Mac")
                : String(localized: "Beim Mac angekommen · die Session hat es noch nicht bestätigt"))
        }
        return !receipt.hasNativeDeliveryEvidence
            ? .accepted(receipt.waitReason ?? String(localized: "Beim Mac angekommen · noch nicht bei der Session")) :
            .received
    }

    /// While something is on its way, the app polls every few seconds instead of every ten.
    /// Only the first minute polls fast; later the normal ten-second rhythm goes on (CloudKit
    /// throttles and the battery pays for more).
    var isAwaitingMac: Bool {
        let now = Date()
        let recent = { (date: Date) in now.timeIntervalSince(date) < 60 }
        return pending.values.contains { recent($0.command.createdAt) }
            || deliveries.contains { recent($0.command.createdAt) && state(of: $0, now: now).isOpen }
            || outbox.contains { entry in
                recent(entry.createdAt)
                    && ([.sending, .sent].contains(delivery(of: entry)) || isAwaitingAnswer(entry))
            }
    }

    /// The Mac's verdict for a command, once it has arrived.
    func result(for commandID: UUID) -> CompanionCommandResult? {
        sync.results[commandID]
    }

    /// The delivery measurement (TC#59): the command as it left, its receipts follow.
    func logSent(_ command: CompanionCommand) {
        if let measurementLog {
            PushLog.recordSent(command, in: measurementLog)
        }
    }
}
