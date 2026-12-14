import Foundation

extension CockpitQuestionCenter {
    /// A planned or skipped post is not a delivered banner. In-flight keys prevent duplicate queueing.
    func announce(_ current: [CockpitQuestion], present: Set<String>, now: Date) {
        let keys = Set(current.map(Self.noticeKey))
        notified.formIntersection(keys)
        quieted.formIntersection(keys)
        for question in current {
            let key = Self.noticeKey(question)
            guard !notified.contains(key), pendingAnnouncements[key] == nil,
                  !suppressesAttention(question, now) else { continue }
            if ledger.wasAnnounced(key)
                || CockpitDismissedNotifications.isDismissed(CockpitDismissedNotifications.token(for: question)) {
                notified.insert(key)
                continue
            }
            let inputAt = [lastInput(question.sessionID), sessionBanners.input(of: question.sessionID)]
                .compactMap(\.self).max()
            let delivery = ledger.delivery(
                for: question, now: now, present: present, inputAt: inputAt, record: false,
            )
            guard delivery != .hold else { continue }
            queueAnnouncement(question, key: key, delivery: delivery, now: now)
        }
    }

    private func queueAnnouncement(
        _ question: CockpitQuestion, key: String, delivery: CockpitNotificationLedger.Delivery, now: Date,
    ) {
        let ticket = UUID()
        pendingAnnouncements[key] = ticket
        showBanner(question, rings: delivery == .ring, replacing: delivery == .replace) { [weak self] result in
            guard let self, pendingAnnouncements[key] == ticket else { return }
            pendingAnnouncements[key] = nil
            guard result == .accepted, isCurrentPresentation(question) else { return }
            ledger.recordBanner(question, rang: delivery == .ring, now: now)
            ledger.recordAnnounced(key, of: question, now: now)
            notified.insert(key)
            quieted.remove(key)
        }
    }

    func showBanner(
        _ question: CockpitQuestion, rings: Bool, replacing: Bool = false,
        completion: @escaping @MainActor (CockpitQuestionBannerPostResult) -> Void = { _ in },
    ) {
        guard !isPresentationSnoozed(question) else { completion(.skipped); return }
        sessionBanners.show(question, replacing: replacing)
        guard !CockpitDismissedNotifications.isDismissed(CockpitDismissedNotifications.token(for: question)) else {
            completion(.skipped)
            return
        }
        notificationCenter.post(CockpitQuestionBanner(question: question, rings: rings), completion: completion)
    }
}
