import CloudKit
import CloudKitCompanionAdapter
import CompanionAPI
import Synchronization
import UserNotifications

/// CloudKit supplies the transport; previews require a separate explicit local opt-in.
final class NotificationService: UNNotificationServiceExtension {
    private let activeDelivery = Mutex<CompanionNotificationDelivery?>(nil)

    override func didReceive(
        _ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void,
    ) {
        let fallback = CompanionNotificationCategories.genericContent(badge: request.content.badge)
        CompanionNotificationPrivacy.quietDuplicate(fallback)
        let delivery = CompanionNotificationDelivery(fallback: fallback, callback: contentHandler)
        let previous = activeDelivery.withLock { current in
            let previous = current
            current = delivery
            return previous
        }
        previous?.finish()
        let names = Self.knownRecordNames(request)
        Task { await Self.process(delivery: delivery, knownRecordNames: names) }
    }

    override func serviceExtensionTimeWillExpire() {
        activeDelivery.withLock { $0 }?.finish()
    }

    @MainActor
    private static func process(delivery: CompanionNotificationDelivery, knownRecordNames: Set<String>) async {
        await CompanionNotificationReconciliation.removeUnboundNotifications()
        guard let alerts = await newAlerts(knownRecordNames: knownRecordNames),
              let ledger = CompanionNotificationLedger.shared else {
            delivery.finish()
            return
        }
        guard !delivery.isFinished else { return }
        await removeClosed(alerts)
        let shown = await shownOccurrences()
        guard (try? alerts.read.validate()) != nil else { delivery.finish(); return }
        for question in alerts.questions where shown.contains(CompanionNotificationPrivacy.occurrenceID(question)) {
            try? alerts.read.withCurrent {
                try ledger.adoptShown(
                    item: question.itemID, occurrence: CompanionNotificationPrivacy.occurrenceID(question),
                )
            }
        }
        if let milestone = alerts.milestone, shown.contains(CompanionNotificationPrivacy.occurrenceID(milestone)) {
            try? alerts.read.withCurrent {
                try ledger.adoptShown(
                    item: "milestone." + milestone.itemID,
                    occurrence: CompanionNotificationPrivacy.occurrenceID(milestone),
                )
            }
        }
        let questions = alerts.questions.filter {
            $0.isDelivering != true && $0.isAttentionSuppressed != true
                && !shown.contains(CompanionNotificationPrivacy.occurrenceID($0))
        }
        for question in questions.dropLast() {
            _ = await post(question, delivery: delivery, ledger: ledger, read: alerts.read)
        }
        _ = await finishNewest(
            questions.last, milestone: alerts.milestone, delivery: delivery, ledger: ledger, read: alerts.read,
        )
        delivery.finish()
    }

    @MainActor
    private static func finishNewest(
        _ question: CompanionQuestion?, milestone: CompanionMilestone?, delivery: CompanionNotificationDelivery,
        ledger: CompanionNotificationLedger, read: CompanionSecureEnvironment.NotificationRead,
    ) async -> Bool {
        guard !delivery.isFinished else { return false }
        if let milestone, milestone.at > question?.askedAt ?? .distantPast,
           let claim = try? read.withCurrent({
               try ledger.claim(
                   item: "milestone." + milestone.itemID,
                   occurrence: CompanionNotificationPrivacy.occurrenceID(milestone),
               )
           }) {
            defer { try? ledger.release(claim) }
            if let question {
                _ = await post(question, delivery: delivery, ledger: ledger, read: read)
            }
            let content = CompanionNotificationCategories.genericContent()
            CompanionNotificationCategories.apply(milestone, to: content)
            await CompanionNotificationBadge.prepare(content)
            return (try? read.withCurrent { try ledger.complete(claim, deliver: { delivery.finish(content) }) }) == true
        }
        guard let question else { return delivery.finish() }
        await CompanionNotificationCategories.registerChoiceCategory(for: question)
        guard !delivery.isFinished, let claim = try? read.withCurrent({
            try ledger.claim(item: question.itemID, occurrence: CompanionNotificationPrivacy.occurrenceID(question))
        }) else { return delivery.finish() }
        defer { try? ledger.release(claim) }
        let content = CompanionNotificationCategories.genericContent()
        CompanionNotificationCategories.apply(question, to: content)
        await CompanionNotificationBadge.prepare(content)
        let completed = (try? read.withCurrent {
            try ledger.complete(claim, deliver: { delivery.finish(content) })
        }) == true
        if completed {
            PushLog.recordPush(question)
        }
        if !completed {
            delivery.finish()
        }
        return completed
    }

    @MainActor
    private static func post(
        _ question: CompanionQuestion, delivery: CompanionNotificationDelivery, ledger: CompanionNotificationLedger,
        read: CompanionSecureEnvironment.NotificationRead,
    ) async -> Bool {
        guard !delivery.isFinished else { return false }
        await CompanionNotificationCategories.registerChoiceCategory(for: question)
        guard !delivery.isFinished else { return false }
        let content = CompanionNotificationCategories.genericContent()
        CompanionNotificationCategories.apply(question, to: content)
        await CompanionNotificationBadge.prepare(content)
        let center = UNUserNotificationCenter.current()
        let request = UNNotificationRequest(
            identifier: CompanionNotificationReconciliation.questionIdentifier(question), content: content,
            trigger: nil,
        )
        do {
            return try await ledger.submit(
                request, item: question.itemID, occurrence: CompanionNotificationPrivacy.occurrenceID(question),
                add: { request in try await enqueue(request, center: center, read: read) }, remove: {
                    center.removePendingNotificationRequests(withIdentifiers: [$0])
                    center.removeDeliveredNotifications(withIdentifiers: [$0])
                }, finalize: { try read.withCurrent($0) },
            )
        } catch { return false }
    }

    /// A query push contributes a candidate name only; the private database supplies authority.
    private static func knownRecordNames(_ request: UNNotificationRequest) -> Set<String> {
        guard let query = CKNotification(fromRemoteNotificationDictionary: request.content
            .userInfo) as? CKQueryNotification,
            query.containerIdentifier == CompanionSchema.containerID, let id = query.recordID else { return [] }
        return [id.recordName]
    }

    private static func shownOccurrences() async -> Set<String> {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications().map(\.request.content)
        let pending = await center.pendingNotificationRequests().map(\.content)
        return Set((delivered + pending).compactMap { CompanionNotificationReconciliation.occurrence(of: $0) })
    }

    private static func removeClosed(_ alerts: Alerts) async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications().map(\.request)
        let pending = await center.pendingNotificationRequests()
        let visible = alerts.questions.filter { $0.isDelivering != true && $0.isAttentionSuppressed != true }
        let current = Dictionary(visible.map {
            ($0.questionID, CompanionNotificationPrivacy.occurrenceID($0))
        }, uniquingKeysWith: { _, latest in latest })
        guard let ledger = CompanionNotificationLedger.shared,
              let active = try? ledger.currentOccurrences() else { return }
        var retained: Set<String> = []
        func stale(_ request: UNNotificationRequest) -> Bool {
            if CompanionNotificationReconciliation.preservesReplacement(
                request.content,
                current: current,
                active: active,
            ) {
                return false
            }
            if CompanionNotificationReconciliation.isStale(
                request.content, open: Set(current.keys), milestones: alerts.milestoneIDs,
                current: current, replacingGeneric: true,
            ) {
                return true
            }
            guard let identity = CompanionNotificationReconciliation.occurrence(of: request.content)
            else { return false }
            return !retained.insert(identity).inserted
        }
        try? alerts.read.withCurrent {
            center.removeDeliveredNotifications(withIdentifiers: delivered.filter(stale).map(\.identifier))
            center.removePendingNotificationRequests(withIdentifiers: pending.filter(stale).map(\.identifier))
        }
    }

    private struct Alerts {
        let read: CompanionSecureEnvironment.NotificationRead
        let questions: [CompanionQuestion]
        let milestone: CompanionMilestone?
        let milestoneIDs: Set<String>
    }

    @MainActor
    private static func newAlerts(knownRecordNames: Set<String>) async -> Alerts? {
        guard let read = try? CompanionSecureEnvironment.notificationRead(),
              let current = await CompanionNotificationReconciliation.readCurrentAlerts(
                  read.transport, knownRecordNames: knownRecordNames, finalize: { try read.withCurrent($0) },
              ), (try? read.validate()) != nil else { return nil }
        return Alerts(
            read: read, questions: current.questions,
            milestone: current.milestones.max { $0.at < $1.at },
            milestoneIDs: Set(current.milestones.map(\.milestoneID)),
        )
    }
}

extension NotificationService {
    @MainActor
    private static func enqueue(
        _ request: UNNotificationRequest, center: UNUserNotificationCenter,
        read: CompanionSecureEnvironment.NotificationRead,
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var enqueued = false
            do {
                try read.withCurrent {
                    center.add(request) { error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume()
                        }
                    }
                    enqueued = true
                }
            } catch {
                // Once enqueued, its callback owns completion. The final ledger guard
                // rejects revocation and removes only this attempt after add completes.
                if !enqueued {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
