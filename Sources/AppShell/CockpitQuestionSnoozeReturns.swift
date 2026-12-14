import CockpitInboxFeature
import CoreDomain
import Foundation

extension CockpitQuestionCenter {
    /// Puts the question off; it answers nothing and approves nothing (`CockpitQuestionSnoozeStore`).
    func snooze(_ question: CockpitQuestion, for option: InboxSnoozeOption = .oneHour, now: Date = Date()) {
        snoozeStore.snooze(question, until: option.until(from: now), now: now)
        questions.removeAll { $0.id == question.id }
        publishSnoozed(all + owed, now: now)
        publishWaiting(now: now)
        settleBanner(leaving: question, candidates: questions, now: now)
        didChange()
    }

    func isPresentationSnoozed(_ question: CockpitQuestion, now: Date = Date()) -> Bool {
        snoozeStore.until(question, now: now) != nil
    }

    func publishSnoozed(_ open: [CockpitQuestion], now: Date) {
        let current = open.compactMap { question in
            snoozeStore.until(question, now: now).map { CockpitSnoozedQuestion(question: question, until: $0) }
        }.sorted { $0.until < $1.until }
        if current != snoozed {
            snoozed = current
        }
    }

    /// `waitingSessionIDs` keeps its gates (no scheduled run, move or note into an open dialog); only the
    /// count of what waits for the user leaves out a session whose every question is put off.
    func publishSnoozedOnly(_ asking: [CockpitQuestion], waiting: Set<SessionID>, now: Date) {
        let attention = Set(asking.filter { !isPresentationSnoozed($0, now: now) }.map(\.sessionID))
        let snoozedOnly = waiting.subtracting(attention)
        if snoozedOnly != snoozedOnlySessionIDs {
            snoozedOnlySessionIDs = snoozedOnly
        }
    }

    /// One pass: a closed question is no longer put off, the group and the count follow what is open,
    /// and what is due rings again.
    func settleSnoozes(_ open: [CockpitQuestion], closed: [CockpitQuestion], returning: [CockpitQuestion], now: Date) {
        closed.forEach { snoozeStore.end($0) }
        publishSnoozed(open, now: now)
        publishWaiting(now: now)
        bringBack(returning, now: now)
    }

    /// The sessions the count shows as waiting: `waitingSessionIDs` without those only put off.
    var attentionSessionIDs: Set<SessionID> {
        waitingSessionIDs.subtracting(snoozedOnlySessionIDs)
    }

    /// What the inbox lists and answers: the shown questions and those put off on the Mac.
    var shownOrSnoozed: [CockpitQuestion] {
        questions + snoozed.map(\.question)
    }

    /// Answered on any way (`resolve`): the question is no longer put off.
    func endSnooze(_ question: CockpitQuestion, now: Date) {
        snoozeStore.end(question)
        publishSnoozed(all + owed, now: now)
    }

    /// A question whose time is up comes back once as a new, ringing banner: the quiet that holds a
    /// re-read of a shown question back, the banner it once had and an earlier ✕ on it do not count for
    /// it. Its key is already out of the store, so it rings exactly once; the regular pass then knows it
    /// as announced.
    func bringBack(_ returning: [CockpitQuestion], now: Date) {
        for question in returning {
            let key = Self.noticeKey(question)
            notified.remove(key)
            quieted.remove(key)
            let ticket = UUID()
            pendingAnnouncements[key] = ticket
            sessionBanners.show(question, replacing: false)
            notificationCenter.post(CockpitQuestionBanner(question: question, rings: true)) { [weak self] result in
                guard let self, pendingAnnouncements[key] == ticket else { return }
                pendingAnnouncements[key] = nil
                guard result == .accepted else { return }
                ledger.recordBanner(question, rang: true, now: now)
                ledger.recordAnnounced(key, of: question, now: now)
                notified.insert(key)
            }
        }
    }

    /// "Zurückholen": the question is no longer put off and shows again with the next pass.
    func unsnooze(_ question: CockpitQuestion, now: Date = Date()) {
        snoozeStore.end(question)
        if !questions.contains(where: { $0.id == question.id }), desk.contains(where: { $0.id == question.id }),
           !isDelivering(question.id), !wasAnswered(question, now: now), !suppressesAttention(question, now) {
            questions.append(question)
        }
        publishSnoozed(desk, now: now)
        publishWaiting(now: now)
        didChange()
    }

    /// When a question comes back, while it is put off; `cockpit_inbox_decisions` lists it as `snoozed_until`.
    func snoozedUntil(_ question: CockpitQuestion, now: Date = Date()) -> Date? {
        snoozeStore.until(question, now: now)
    }
}
