import CompanionAPI
import Foundation
import UserNotifications

extension CompanionNotificationReconciliation {
    nonisolated static func isUnbound(_ content: UNNotificationContent) -> Bool {
        let info = content.userInfo
        return (info[CompanionNotificationCategories.questionKey] as? String)?.isEmpty != false
            && (info[CompanionNotificationCategories.milestoneKey] as? String)?.isEmpty != false
            && (info[CompanionNotificationCategories.unsentKey] as? String)?.isEmpty != false
    }

    nonisolated static func questionIdentifier(_ question: CompanionQuestion) -> String {
        "question.\(question.itemID).\(CompanionNotificationPrivacy.occurrenceID(question))"
    }

    static func confirmDeleted(
        _ names: Set<String>, read: CompanionNotificationLedger.ReadTicket,
        ledger: CompanionNotificationLedger? = .shared,
    ) -> Bool {
        guard !names.isEmpty else { return true }
        guard let ledger else { return false }
        do {
            try ledger.confirmDeleted(recordNames: names, read: read)
            return true
        } catch { return false }
    }

    static func decodeAlerts(
        _ items: [CompanionEnvelope],
    ) -> (questions: [CompanionQuestion], milestones: [CompanionMilestone])? {
        guard let questions = try? items.filter({ $0.kind == .question }).map({ item in
            guard let question = try item.decode(CompanionQuestion.self), question.itemID == item.id
            else { throw CompanionNotificationLedger.Failure.corrupt }
            return question
        }), let milestones = try? items.filter({ $0.kind == .milestone }).map({ item in
            guard let milestone = try item.decode(CompanionMilestone.self), milestone.itemID == item.id
            else { throw CompanionNotificationLedger.Failure.corrupt }
            return milestone
        }) else { return nil }
        return (questions.sorted { $0.askedAt < $1.askedAt }, milestones)
    }

    static func publishSnapshot(
        questions: [CompanionQuestion], milestones: [CompanionMilestone], read: CompanionNotificationLedger.ReadTicket?,
        ledger: CompanionNotificationLedger? = .shared, deletedRecordNames: Set<String> = [],
        coveredRecordNames: Set<String>? = nil,
    ) -> Bool {
        guard let ledger, let read else { return false }
        let notices = questions.map { ($0.itemID, CompanionNotificationPrivacy.occurrenceID($0)) }
            + milestones.map { ("milestone." + $0.itemID, CompanionNotificationPrivacy.occurrenceID($0)) }
        let current = Dictionary(notices, uniquingKeysWith: { _, latest in latest })
        return (try? ledger.applySnapshot(
            current, generation: read.generation, closedRecordNames: deletedRecordNames, read: read,
            coveredRecordNames: coveredRecordNames,
        )) == true
    }

    /// Transport-only notices never need a current question snapshot to be removed.
    static func unboundRemoval(delivered: [UNNotificationRequest], pending: [UNNotificationRequest]) -> Removal {
        Removal(
            delivered: delivered.filter { isUnbound($0.content) }.map(\.identifier),
            pending: pending.filter { isUnbound($0.content) }.map(\.identifier),
        )
    }

    static func removeUnboundNotifications() async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications().map(\.request)
        let pending = await center.pendingNotificationRequests()
        let removal = unboundRemoval(delivered: delivered, pending: pending)
        center.removeDeliveredNotifications(withIdentifiers: removal.delivered)
        center.removePendingNotificationRequests(withIdentifiers: removal.pending)
    }

    static func removeStaleNotifications(
        open: Set<String>, milestones: Set<String>, questions: [CompanionQuestion],
        isCurrent: () -> Bool = { true },
    ) async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications().map(\.request)
        let pending = await center.pendingNotificationRequests()
        guard isCurrent() else { return }
        let removal = await reconcileCurrent(
            open: open, milestones: milestones, questions: questions, delivered: delivered, pending: pending,
            isCurrent: isCurrent,
        )
        guard isCurrent() else { return }
        center.removeDeliveredNotifications(withIdentifiers: removal.delivered)
        center.removePendingNotificationRequests(withIdentifiers: removal.pending)
    }

    static func reconcileCurrent(
        open: Set<String>, milestones: Set<String>, questions: [CompanionQuestion],
        delivered: [UNNotificationRequest], pending: [UNNotificationRequest], isCurrent: () -> Bool = { true },
    ) async -> Removal {
        guard let ledger = CompanionNotificationLedger.shared,
              let active = try? ledger.currentOccurrences() else { return Removal() }
        let center = UNUserNotificationCenter.current()
        let current = Dictionary(questions.map { ($0.questionID, $0) }, uniquingKeysWith: { _, latest in latest })
        for request in delivered + pending {
            if let id = request.content.userInfo[CompanionNotificationCategories.questionKey] as? String,
               let question = current[id], let identity = occurrence(of: request.content),
               identity == CompanionNotificationPrivacy.occurrenceID(question) {
                try? ledger.adoptShown(item: question.itemID, occurrence: identity)
            }
        }
        return await reconcile(
            open: open, milestones: milestones, questions: questions, delivered: delivered, pending: pending,
            wasAnnounced: { _ in false }, markAnnounced: { _ in },
            submit: { request in
                guard isCurrent() else { throw CompanionNotificationLedger.Failure.unavailable }
                if request.content.userInfo[CompanionNotificationCategories.unsentKey] != nil {
                    try await center.add(request)
                    return
                }
                guard let id = request.content.userInfo[CompanionNotificationCategories.questionKey] as? String,
                      let identity = occurrence(of: request.content),
                      // After an OS add, the occurrence ledger owns completion, even if a newer
                      // refresh already adopted that still-current notice.
                      try await ledger.submit(
                          request, item: CompanionQuestion.stableID(for: id), occurrence: identity,
                          add: { try await center.add($0) }, remove: {
                              center.removePendingNotificationRequests(withIdentifiers: [$0])
                              center.removeDeliveredNotifications(withIdentifiers: [$0])
                          },
                      ) else { throw CompanionNotificationLedger.Failure.unavailable }
            }, retainedOccurrences: active,
        )
    }

    nonisolated static func preservesReplacement(
        _ content: UNNotificationContent, current: [String: String], active: Set<String>,
    ) -> Bool {
        guard let identity = occurrence(of: content), active.contains(identity) else { return false }
        guard let id = content.userInfo[CompanionNotificationCategories.questionKey] as? String else {
            return true
        }
        return current[id] != identity
    }
}

extension CompanionNotificationPresentation {
    /// Suppress transport-only foreground alerts before any potentially slow cloud read.
    func present(
        complete: @escaping @Sendable (UNNotificationPresentationOptions) -> Void,
        refresh: @escaping @MainActor @Sendable () async -> ([String: CompanionQuestion], Bool),
    ) {
        if isQuiet {
            complete([])
        }
        Task { @MainActor in
            let (questions, current) = await refresh()
            guard !isQuiet else { return }
            complete(options(questions: questions, isCurrent: current))
        }
    }
}

struct CompanionNotificationPresentation: Sendable {
    let questionID: String?
    let occurrence: String?
    let isQuiet: Bool
    let isPassive: Bool

    init(_ content: UNNotificationContent) {
        questionID = content.userInfo[CompanionNotificationCategories.questionKey] as? String
        occurrence = CompanionNotificationReconciliation.occurrence(of: content)
        isPassive = content.interruptionLevel == .passive
        isQuiet = content.userInfo[CompanionNotificationPrivacy.quietKey] != nil
            || CompanionNotificationReconciliation.isUnbound(content)
    }

    @MainActor
    func options(questions: [String: CompanionQuestion], isCurrent: Bool) -> UNNotificationPresentationOptions {
        guard !isQuiet else { return [] }
        if let questionID {
            guard isCurrent, let question = questions[questionID], question.isDelivering != true,
                  question.isAttentionSuppressed != true,
                  occurrence == CompanionNotificationPrivacy.occurrenceID(question) else { return [] }
        }
        return isPassive ? [.list, .badge] : [.banner, .sound, .list, .badge]
    }
}

extension CompanionNotificationLedger.ReadTicket {
    var recordNames: Set<String> {
        Set(bindings.keys.map { $0.hasPrefix("milestone.") ? $0 : "question." + $0 })
    }

    func matches(_ item: String, occurrence: String?, observed: UInt64?) -> Bool {
        guard let binding = bindings[item] else { return occurrence == nil }
        return binding.occurrence == occurrence && binding.observed == observed
    }
}
