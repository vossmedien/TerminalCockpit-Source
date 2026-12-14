import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation
import OrchestrationFeature

/// Keeps the open questions, gives each session one banner on the Mac and remembers snoozes.
@MainActor
@Observable
final class CockpitQuestionCenter {
    var questions: [CockpitQuestion] = [] {
        didSet { CockpitStallDiagnostics.recordQuestions(questions.count) }
    }

    @ObservationIgnored private(set) var all: [CockpitQuestion] = []
    /// Questions their sessions went on from that the user still owes an answer (`owes`). Shown and
    /// answerable (`desk`), but no session waits on them: `all` stays what the sessions ask now.
    var owed: [CockpitQuestion] {
        closures.owed.filter { answeredAt[$0.id] == nil }
    }

    /// Occurrences read now, owed or closing: the Inbox leaves these to the center until they closed.
    var trackedOccurrences: Set<String> {
        Set(closures.tracked.compactMap(\.occurrenceID))
    }

    @ObservationIgnored var suppressesAttention: (CockpitQuestion, Date) -> Bool = { _, _ in false }
    /// Sessions awaiting native input, snoozed questions included. Failed-delegation attention
    /// cards and answers on their way do not mean that the session waits for the user.
    private(set) var waitingSessionIDs: Set<SessionID> = []
    @ObservationIgnored var notified = Set<String>()
    @ObservationIgnored var quieted = Set<String>()
    @ObservationIgnored var pendingAnnouncements: [String: UUID] = [:]
    /// "Zurückstellen" (`CockpitQuestionSnoozeStore`): what is put off, and sessions waiting only on that.
    @ObservationIgnored var snoozeStore = CockpitQuestionSnoozeStore()
    var snoozed: [CockpitSnoozedQuestion] = []
    var snoozedOnlySessionIDs: Set<SessionID> = []
    /// Answered questions stay hidden while the answer travels to the session.
    @ObservationIgnored private var answeredAt: [String: Date] = [:]
    /// When each open question was first read, for the user's head start over notes (`blocksNoteInput`).
    @ObservationIgnored private var firstSeen: [String: Date] = [:]
    /// A question that really closed takes its answered mark and its notification quiet along:
    /// the same text again is a new dialog, which shows and rings.
    @ObservationIgnored var closures = ClosedQuestionTracker()
    /// A running session whose history tells the user's own turns from notes, and when the user (or the
    /// coordinator for them) last wrote to it; the question loop wires both. Unknown owes nothing.
    @ObservationIgnored var canOwe: (SessionID) -> Bool = { _ in false }
    @ObservationIgnored var userTurn: (SessionID) -> Date? = { _ in nil }
    /// Confirmed closed occurrences, retained for the Inbox projection; never inferred from one missing read.
    @ObservationIgnored private(set) var closedDialogOccurrences: [CockpitQuestion] = []
    /// Projection scheduling only, never evidence of an applied resolution.
    @ObservationIgnored var inboxResolutionOffset = 0
    /// Called when the open questions or a confirmed closure changed; the Inbox projection wakes on it.
    @ObservationIgnored var didChange: @MainActor () -> Void = {}
    @ObservationIgnored var notificationCenter: any CockpitQuestionBannerCenter = SystemQuestionBannerCenter()
    @ObservationIgnored var sessionBanners = CockpitSessionBanners()
    @ObservationIgnored var ledger = CockpitNotificationLedger()
    /// When the user or a message last reached a session outside the Cockpit's answers: a key in its
    /// tile, a queued input, a message. A question after that is no other read of the banner's.
    @ObservationIgnored var lastInput: (SessionID) -> Date? = { _ in nil }
    /// Answers on their way: the question stays hidden while the text travels. Its card came back
    /// as soon as the pointer left the cards, and a failed delivery left it without a word.
    @ObservationIgnored private var delivering = Set<String>()
    /// The user's own text that did not reach its session, for the card to offer again.
    private var heldReplies = CockpitQuestionHeldReplies()
    @ObservationIgnored var replySource: (CockpitQuestion) -> CockpitQuestionNotificationBinding.Source? = { _ in nil }
    var undelivered: [String: String] {
        heldReplies.offers(for: desk, source: replySource)
    }

    /// Questions whose answer on its way, or given, is YOLO's and not the user's own.
    @ObservationIgnored private var automatic = Set<String>()
    @ObservationIgnored private var notificationSweep = CockpitQuestionNotificationSweep()
    @ObservationIgnored private var presentQuestionIDs = Set<String>()
    var sweep: Task<Void, Never>? {
        notificationSweep.task
    }

    /// `present` are all questions the sessions still show, also those taken off `current` (by
    /// YOLO); only a question gone from them has closed.
    func update(_ current: [CockpitQuestion], present: [CockpitQuestion]? = nil, now: Date = Date()) {
        let observed = inboxDatedQuestions(current, now: now)
        let present = present.map { inboxDatedQuestions($0, now: now) } ?? observed
        answeredAt = answeredAt.filter { now.timeIntervalSince($0.value) < Self.answeredGrace }
        let owing = owes(present, on: desk, now: now), shown = desk
        let closed = recordClosedDialogs(closures.closed(present: present, now: now, owed: owing))
        for question in closed {
            heldReplies.settle(question)
            answeredAt[question.id] = nil
            automatic.remove(question.id)
            ledger.forget(question)
            sessionBanners.forget(question.id)
            settleBanner(leaving: question, candidates: observed + owed, keeping: closures.tracked, now: now)
        }
        let open = Set(present.map(\.id)).union(closures.owed.map(\.id))
        presentQuestionIDs = open
        CockpitQuestionDrafts.shared.retain(open)
        notificationSweep.update(open: open, now: now, center: notificationCenter, ledger: ledger) { [weak self] in
            self?.presentQuestionIDs ?? []
        }
        heldReplies.settleSuperseded(by: present)
        let current = observed.filter { answeredAt[$0.id] == nil }
        all = current
        firstSeen = current.reduce(into: [:]) { seen, question in
            seen[Self.instanceKey(question)] = firstSeen[Self.instanceKey(question)] ?? now
        }
        let returning = snoozeStore.takeDue(current + owed, now: now)
        let visible = (current + owed).filter {
            !isPresentationSnoozed($0, now: now) && !delivering.contains($0.id) && !suppressesAttention($0, now)
        }
        for question in current + owed where suppressesAttention(question, now) {
            settleBanner(leaving: question, candidates: visible, now: now)
        }
        if visible != questions {
            questions = visible
        }
        settleSnoozes(current + owed, closed: closed, returning: returning.filter(visible.contains), now: now)
        announce(visible, present: open, now: now)
        if shown != desk || !closed.isEmpty {
            didChange()
        }
    }

    /// A question gone from the sessions that has not closed yet: its banner is still up.
    func closingQuestion(id: String) -> CockpitQuestion? {
        question(id: id) == nil ? closures.question(id: id) : nil
    }

    func isCurrentPresentation(_ question: CockpitQuestion, now: Date = Date()) -> Bool {
        !isPresentationSnoozed(question, now: now) && !wasAnswered(question, now: now)
            && !isDelivering(question.id) && !suppressesAttention(question, now)
            && questions.contains {
                CockpitQuestionPresentationSnoozes.key($0) == CockpitQuestionPresentationSnoozes.key(question)
                    && $0.route == question.route && $0.source == question.source
            }
    }

    /// Answered recently, so an answer on its way is not sent twice.
    func wasAnswered(_ question: CockpitQuestion, now: Date = Date()) -> Bool {
        answeredAt[question.id].map { now.timeIntervalSince($0) < Self.answeredGrace } ?? false
    }

    func resolve(_ question: CockpitQuestion, now: Date = Date()) {
        answeredAt[question.id] = now
        endSnooze(question, now: now)
        heldReplies.settle(question)
        noteInput(to: question.sessionID, now: now)
        questions.removeAll { $0.id == question.id }
        publishWaiting()
        settleBanner(leaving: question, candidates: all, now: now)
    }

    func beginDelivery(_ question: CockpitQuestion, automatic isAutomatic: Bool = false) {
        delivering.insert(question.id)
        noteInput(to: question.sessionID)
        if isAutomatic {
            automatic.insert(question.id)
        } else {
            automatic.remove(question.id)
        }
        heldReplies.begin(question, source: replySource(question))
        questions.removeAll { $0.id == question.id }
        publishWaiting()
    }

    /// A question still open returns with the next read, with `unsentText` for its card.
    func endDelivery(_ question: CockpitQuestion, unsentText: String?) {
        delivering.remove(question.id)
        heldReplies.finish(question, text: unsentText)
        publishWaiting()
    }

    /// An answer or a pressed option went to the session: its next question is a new one, not another
    /// read of the one its banner shows.
    func noteInput(to session: SessionID, now: Date = Date()) {
        sessionBanners.noteInput(to: session, at: now)
    }

    /// The user's words for a question that did not reach it, offered on its card.
    func offerUnsent(_ text: String, for id: String) {
        guard let question = question(id: id) else { return }
        heldReplies.offer(text, for: question, source: replySource(question))
    }

    /// The answer is on its way to the session, e.g. waiting for a free input line.
    func isDelivering(_ id: String) -> Bool {
        delivering.contains(id)
    }

    func isDelivering(to sessionID: SessionID) -> Bool {
        desk.contains { $0.sessionID == sessionID && delivering.contains($0.id) }
    }

    /// A failed delegation is an attention card, not a native input prompt. It must not prevent
    /// the lead from receiving the technical handback that resolves the failure.
    func blocksNativeInput(to sessionID: SessionID) -> Bool {
        all.contains { $0.sessionID == sessionID && waitsForNativeInput($0) }
    }

    /// Notes and handbacks wait while a dialog or selection is open, and are let in once it closed. A
    /// question that only ended the session's turn at a free input line gives the user a head start,
    /// then the note goes in as the next turn: an owner's note was the very answer a lead waited for,
    /// and held as NOTE_WAITING_FOR_USER until it expired, it never arrived (#30, 19.10.2026).
    /// The user's own reply that did not go in yet keeps its place.
    /// `ownChannel`: the note goes over the tile's socket beside any question (wacht-nbg lead, notes held for
    /// good as NOTE_WAITING_FOR_USER, 25.10.2026); only the user's unsent reply holds it.
    func blocksNoteInput(to sessionID: SessionID, now: Date = Date(), ownChannel: Bool = false) -> Bool {
        if heldReplies.hasUnsentReply(for: sessionID, source: replySource, unless: isOwed) {
            return true
        }
        return !ownChannel && all.contains { question in
            question.sessionID == sessionID && waitsForNativeInput(question)
                && !(Self.isTurnEndPrompt(question) && (staysOwed(question)
                        || now.timeIntervalSince(askedAt(question, now: now)) >= Self.userAnswerHeadStart))
        }
    }

    /// When this instance was asked: its own start where the read knows it, else its first read here.
    private func askedAt(_ question: CockpitQuestion, now: Date) -> Date {
        question.askedAt ?? firstSeen[Self.instanceKey(question)] ?? now
    }

    /// The same words asked again after an answer are another instance with its own head start.
    private static func instanceKey(_ question: CockpitQuestion) -> String {
        [question.id, question.occurrenceID ?? "", question.askedAt.map { "\($0.timeIntervalSince1970)" } ?? ""]
            .joined(separator: "|")
    }

    private func waitsForNativeInput(_ question: CockpitQuestion) -> Bool {
        answeredAt[question.id] == nil && !delivering.contains(question.id)
            && !(question.source == .delegation && question.route == .terminal)
    }

    /// Someone answers a question of this session: answered while it still shows, on its way (card,
    /// banner, iPhone, YOLO) or waiting on its card to be sent again. The coordinator's message stays
    /// back; the journal says whether the user or YOLO answered.
    func coordinatorHold(for sessionID: SessionID, now: Date = Date()) -> OrchestrationDeliveryHold? {
        if heldReplies.hasUnsentReply(for: sessionID, source: replySource, unless: isOwed) {
            return .user
        }
        let recent = answeredAt.filter { now.timeIntervalSince($0.value) < Self.answeredGrace }.keys
        let answering = delivering.union(recent)
            .filter { $0.hasPrefix(sessionID.rawValue.uuidString + "|") }
        guard !answering.isEmpty else { return nil }
        return answering.isSubset(of: automatic) ? .automatic : .user
    }

    func publishWaiting(now: Date = Date()) {
        let asking = all.filter(waitsForNativeInput)
        let waiting = Set(asking.map(\.sessionID))
        if waiting != waitingSessionIDs {
            waitingSessionIDs = waiting
        }
        publishSnoozedOnly(asking, waiting: waiting, now: now)
    }
}

extension CockpitQuestionCenter {
    /// Its question closed or was answered: the banner stays while one of its session is open, see TC#121.
    /// `keeping`: open, though missed by this read; it keeps a closing question's banner, but takes none.
    func settleBanner(
        leaving question: CockpitQuestion, candidates: [CockpitQuestion], keeping: [CockpitQuestion] = [], now: Date,
    ) {
        let session = question.sessionID
        guard sessionBanners.shows(question.id, of: session) ?? ledger.bannerShows(question) else { return }
        let open = (candidates + keeping).filter { other in
            other.sessionID == session && other.id != question.id && answeredAt[other.id] == nil
                && !delivering.contains(other.id) && !isPresentationSnoozed(other, now: now)
                && !suppressesAttention(other, now)
        }
        let announced = open.first { ledger.wasAnnounced(Self.noticeKey($0)) }
        if let remaining = announced, candidates.contains(remaining) {
            ledger.recordBanner(remaining, rang: false, now: now)
            showBanner(remaining, rings: false)
        } else if let held = open.first, closures.question(id: question.id) == nil {
            sessionBanners.show(held, replacing: candidates.contains(held))
        } else {
            sessionBanners.withdraw(session)
            ledger.closeBanner(of: session)
            notificationCenter.withdraw([CockpitQuestionNotifications.identifier(for: session)])
        }
    }

    /// Asks for permission once at start, so the first question is not lost to the prompt.
    func prepareNotifications() {
        if let system = notificationCenter as? SystemQuestionBannerCenter {
            system.isCurrent = { [weak self] in self?.isCurrentPresentation($0) == true }
        }
        notificationCenter.prepare()
    }

    private func recordClosedDialogs(_ closed: [CockpitQuestion]) -> [CockpitQuestion] {
        let dialogs = closed.filter { $0.dialog != nil || $0.source.family == "terminal" }
        closedDialogOccurrences = Array((closedDialogOccurrences + dialogs).suffix(200))
        return closed
    }
}
