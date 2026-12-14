import CockpitInboxFeature
import Foundation

/// Inbox answers (`cockpit_inbox_action answer`) beside the inbox pass, one at a time per session
/// (TC#133). Before, the pass awaited each answer up to five minutes: one busy tile held every later
/// action, whose question meanwhile changed or closed, and the answer failed silently. Now an attempt
/// is short, an answer that typed nothing waits durably in its receipt (`InboxAnswerDelivery`) and is
/// tried again, an answer whose question closed goes to the session as a Cockpit message, and a final
/// failure is announced. The effects come from `Hooks`, so the order is testable without a tile.
/// TC#405: nothing stays `queued` for good. A waiting answer fails with its reason after
/// `InboxAnswerPolicy.deliveryLimit` of this run, an attempt that hangs past `hungAfter` ends `unknown` and frees
/// its session, and a note still unaccepted after `noteLimit` is withdrawn from the journal (or left unconfirmed).
@MainActor
final class CockpitInboxAnswerQueue {
    static let shared = CockpitInboxAnswerQueue()
    /// How long one attempt waits for a free input; then the answer waits durably again.
    static let attemptLength: TimeInterval = 45
    /// Set for an attempt's typing (`deliverAnswerText`): its wait is short, the receipt carries on.
    @TaskLocal static var attemptDeadline: TimeInterval?
    /// Set for an attempt's typing (`typeWhenFree`): marked right before its first paste or Return.
    @TaskLocal static var typingProbe: TypingProbe?
    /// Set for an attempt (`deliverInboxAnswer`): a hook pick kept for one of several questions names the
    /// questions still open, so the attempt reads as kept, not delivered (TC#288).
    @TaskLocal static var keptPick: KeptPick?
    /// After a start the question center may not list a question its tile still shows; until then an
    /// answer whose question the inbox still holds open waits instead of becoming a note.
    static let recognitionGrace: TimeInterval = 120

    @MainActor
    final class TypingProbe {
        var mayHaveSent = false
    }

    @MainActor
    final class KeptPick {
        var open: String?
    }

    /// One attempt's typing: short (`attemptLength`), with its typing probe. `kept` names the questions
    /// still open where the attempt only kept a pick for one of several (TC#288).
    static func attempting(
        probe: TypingProbe, _ body: @MainActor () async -> Bool,
    ) async -> (delivered: Bool, kept: String?) {
        let kept = KeptPick()
        let delivered = await $attemptDeadline.withValue(attemptLength) {
            await $typingProbe.withValue(probe) {
                await $keptPick.withValue(kept) { await body() }
            }
        }
        return (delivered, kept.open)
    }

    /// When this queue began; with `recognitionGrace` the window after an app start, and the earliest anchor
    /// of an answer's deadline (TC#405).
    let startedAt: Date
    private let clock: @MainActor () -> Date

    init(startedAt: Date = Date(), clock: @escaping @MainActor () -> Date = { Date() }) {
        self.startedAt = startedAt
        self.clock = clock
    }

    enum NoteState: Equatable {
        case pending
        case delivered
        case failed(String)
        /// The journal cannot tell whether the note went in; it is never sent again.
        case unconfirmed(String)
    }

    enum Announcement: Equatable {
        case waiting(String)
        case delivered(String?)
        /// A pick kept for one of several questions; delivered comes with the last pick (TC#288).
        case kept(String)
        case failed(String)
        case unconfirmed(String)
    }

    struct Hooks {
        /// The session an answer is for, to keep one attempt per session; nil when not known.
        var sessionKey: @MainActor (InboxActionRequest) async -> String?
        var attempt: @MainActor (InboxActionRequest) async -> InboxAnswerAttempt
        var noteState: @MainActor (String) async -> NoteState
        var announce: @MainActor (InboxActionRequest, Announcement) async -> Void
        /// A note past `noteLimit`: withdraw it while it still waits; the state it ends in (TC#405).
        var expireNote: @MainActor (_ intent: String, _ reason: String) async -> NoteState = { _, reason in
            .unconfirmed(reason)
        }
    }

    private var running: [String: Task<Void, Never>] = [:]
    /// Each attempt under way: its receipt, session key and start, to end one that hangs (TC#405).
    private var underWay: [String: (receipt: InboxActionReceipt, key: String, began: Date)] = [:]
    private var abandoned = Set<String>()
    private var busySessions = Set<String>()
    private var recovered = Set<String>()

    /// Starts the due answers among `queued` and returns at once; anything else in it is not touched.
    /// An overdue answer gets one more attempt; an attempt that hangs past `hungAfter` ends (TC#405).
    func start(_ queued: [InboxActionReceipt], desk: InboxDecisionDesk, now: Date? = nil, hooks: Hooks) async {
        let now = now ?? clock()
        if recovered.insert(desk.directory.path).inserted {
            _ = await Task.detached(priority: .utility) { desk.recoverInterruptedRequeues() }.value
        }
        for (id, entry) in underWay where now.timeIntervalSince(entry.began) >= Self.hungAfter {
            await abandon(id, desk: desk, hooks: hooks)
        }
        for receipt in queued where receipt.request.action == .answer && running[receipt.request.id] == nil {
            let overdue = InboxAnswerPolicy.isOverdue(anchor: deadlineAnchor(receipt), now: now)
            guard overdue || (receipt.delivery?.nextAttemptAt ?? .distantPast) <= now else { continue }
            let key = await hooks.sessionKey(receipt.request) ?? receipt.request.id
            guard !busySessions.contains(key), running[receipt.request.id] == nil,
                  await Task.detached(priority: .utility, operation: { (try? desk.claim(receipt)) == true }).value
            else { continue }
            busySessions.insert(key)
            let id = receipt.request.id
            underWay[id] = (receipt, key, now)
            running[id] = Task { @MainActor in
                let outcome = await hooks.attempt(receipt.request)
                // Ended meanwhile as hung: its receipt and its session are no longer this attempt's.
                guard abandoned.remove(id) == nil else { return }
                // `hungAfter` covers the attempt only: once it returned, settling is never cut off.
                underWay[id] = nil
                await settle(receipt, outcome: outcome, desk: desk, hooks: hooks)
                busySessions.remove(key)
                running[id] = nil
            }
        }
    }

    /// Follows the answers that went out as notes until their journal entry settles.
    /// A note past `noteLimit` of this run is withdrawn while it waits, so its receipt ends (TC#405).
    func track(desk: InboxDecisionDesk, hooks: Hooks) async {
        let notes = await Task.detached(priority: .utility) { desk.noteTracking() }.value
        for receipt in notes {
            guard let intent = receipt.delivery?.noteIntentID else { continue }
            let (phase, detail, announcement): (InboxActionReceipt.Phase, String?, Announcement)
            var state = await hooks.noteState(intent)
            let anchor = InboxAnswerPolicy.deadlineAnchor(since: receipt.updatedAt, runStartedAt: startedAt)
            if state == .pending,
               InboxAnswerPolicy.isOverdue(anchor: anchor, limit: InboxAnswerPolicy.noteLimit, now: clock()) {
                state = await hooks.expireNote(intent, InboxAnswerPolicy.noteExpiredText)
                // A journal that stays unreadable must not hold the receipt for good either.
                if state == .pending,
                   InboxAnswerPolicy.isOverdue(anchor: anchor, limit: 2 * InboxAnswerPolicy.noteLimit, now: clock()) {
                    state = .unconfirmed(Self.journalUnreadableText)
                }
            }
            switch state {
            case .pending: continue
            case .delivered:
                // Only an answer whose question had closed says so; a lead's open question just took it.
                let noted = receipt.delivery?.reason == InboxAnswerPolicy.closedText ? InboxAnswerPolicy.notedText : nil
                (phase, detail, announcement) = (.done, noted, .delivered(noted))
            case let .failed(reason):
                (phase, detail, announcement) = (.failed, Self.failureDetail(reason), .failed(reason))
            case let .unconfirmed(reason):
                (phase, detail, announcement) = (.unknown, reason, .unconfirmed(reason))
            }
            await Task.detached(priority: .utility) { try? desk.finish(receipt, phase: phase, detail: detail) }.value
            await hooks.announce(receipt.request, announcement)
        }
    }

    /// Waits for the attempts under way; for tests and an orderly end.
    func settled() async {
        while let task = running.values.first {
            await task.value
        }
    }

    private func settle(
        _ receipt: InboxActionReceipt, outcome: InboxAnswerAttempt, desk: InboxDecisionDesk, hooks: Hooks,
    ) async {
        let step = InboxAnswerPolicy.step(
            after: outcome, previous: receipt.delivery, now: clock(), waitingSince: deadlineAnchor(receipt),
        )
        let announcement: Announcement
        switch step {
        case let .done(detail):
            await Task.detached(priority: .utility) { try? desk.finish(receipt, phase: .done, detail: detail) }.value
            announcement = .delivered(detail)
        case let .kept(detail):
            await Task.detached(priority: .utility) { try? desk.finish(receipt, phase: .done, detail: detail) }.value
            announcement = .kept(detail)
        case let .wait(delivery):
            let written = await Task.detached(priority: .utility) {
                Self.write { try desk.requeue(receipt, delivery: delivery) }
            }.value
            announcement = written.map(Announcement.unconfirmed) ?? .waiting(delivery.reason ?? "")
        case let .trackNote(delivery):
            let written = await Task.detached(priority: .utility) {
                Self.write { try desk.trackNote(receipt, delivery: delivery) }
            }.value
            announcement = written.map(Announcement.unconfirmed)
                ?? .waiting(delivery.reason ?? InboxAnswerPolicy.closedText)
        case let .fail(reason):
            let detail = Self.failureDetail(reason)
            await Task.detached(priority: .utility) { try? desk.finish(receipt, phase: .failed, detail: detail) }.value
            announcement = .failed(reason)
        }
        await hooks.announce(receipt.request, announcement)
    }

    /// The deadline's anchor: the answer's first wait, else its entry, never before this run began.
    private func deadlineAnchor(_ receipt: InboxActionReceipt) -> Date {
        InboxAnswerPolicy.deadlineAnchor(
            since: receipt.delivery?.since ?? receipt.request.createdAt, runStartedAt: startedAt,
            queuedAt: receipt.request.createdAt,
        )
    }

    /// An attempt that ran this long hangs: it ends `unknown` with its reason, never tried again, and its
    /// session takes the next answer. A late result of it is dropped. The cancellation is cooperative: typing
    /// stops at its next check (`Task.isCancelled` in the guarded typing slot); a wait that ignores it may still
    /// end later, which is why the receipt says unknown and never sent.
    private func abandon(_ id: String, desk: InboxDecisionDesk, hooks: Hooks) async {
        guard let entry = underWay.removeValue(forKey: id) else { return }
        abandoned.insert(id)
        running.removeValue(forKey: id)?.cancel()
        busySessions.remove(entry.key)
        let receipt = entry.receipt, detail = Self.hungText
        await Task.detached(priority: .utility) { try? desk.finish(receipt, phase: .unknown, detail: detail) }.value
        await hooks.announce(receipt.request, .unconfirmed(Self.hungText))
    }

    static let hungAfter: TimeInterval = 5 * 60
    static let journalUnreadableText = "Die Mitteilung mit der Antwort ließ sich weder bestätigen noch aus dem "
        + "Eingabejournal zurückziehen; ob sie ankam, ist unbekannt. Bitte in der Session nachsehen."
    static let hungText = "Der Zustellversuch kam nach \(Int(hungAfter / 60)) Minuten nicht zu Ende; ob die Antwort "
        + "ankam, ist unbekannt. Sie wird nicht erneut gesendet; bitte in der Session nachsehen."

    /// Nil when the receipt was written; else why not. The receipt then stays claimed (`unknown`) and is
    /// never tried again, so the announcement must not say it waits.
    nonisolated static func write(_ update: () throws -> Void) -> String? {
        do {
            try update()
            return nil
        } catch {
            return "Die Quittung der Antwort konnte nicht geschrieben werden (\(error.localizedDescription)); "
                + "sie wird nicht erneut versucht."
        }
    }

    static func failureDetail(_ reason: String) -> String {
        CockpitRootView.undeliveredAnswerDetail(reason: reason)
    }
}
