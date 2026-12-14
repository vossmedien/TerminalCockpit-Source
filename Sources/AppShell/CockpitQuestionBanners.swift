import CoreDomain
import Foundation
import UserNotifications

/// A question's banner on the Mac, under its session's identifier: a newer question of the session
/// replaces the delivered banner instead of adding one, and rings only when it is really new.
struct CockpitQuestionBanner: Equatable {
    let question: CockpitQuestion
    let rings: Bool

    var identifier: String {
        CockpitQuestionNotifications.identifier(for: question.sessionID)
    }
}

enum CockpitQuestionBannerPostResult: Equatable {
    case accepted
    case skipped
    case failed
}

/// Where question banners go: Notification Center in the app, a fake in tests.
@MainActor
protocol CockpitQuestionBannerCenter: AnyObject {
    /// Asks for permission once, so the first question is not lost to the prompt.
    func prepare()
    func post(
        _ banner: CockpitQuestionBanner,
        completion: @escaping @MainActor (CockpitQuestionBannerPostResult) -> Void,
    )
    func withdraw(_ identifiers: [String])
    /// The banners Notification Center holds, for the sweep.
    func delivered() async -> [CockpitStaleQuestionNotifications.Banner]
}

extension CockpitQuestionBannerCenter {
    func post(_ banner: CockpitQuestionBanner) {
        post(banner, completion: { _ in })
    }
}

@MainActor
final class SystemQuestionBannerCenter: CockpitQuestionBannerCenter {
    private var didRequestAuthorization = false
    /// A session's posts and withdrawals reach Notification Center in their order: a dialog page's
    /// banner waits for its buttons, and a later banner of the session must not land before it.
    private let queue = CockpitQuestionBannerQueue()
    /// Root binds this to the exact current question/instance, delivery and source state.
    /// Queue invalidation also protects post/withdraw ordering without a composition callback.
    var isCurrent: (CockpitQuestion) -> Bool = { _ in true }
    /// Captures the source before queueing; a replacement runtime must not inherit an old post.
    var bindSource: (CockpitQuestion) -> (@MainActor () -> Bool) = { _ in { true } }

    func prepare() {
        guard !didRequestAuthorization else { return }
        didRequestAuthorization = true
        let center = UNUserNotificationCenter.current()
        center.setNotificationCategories(Set([
            CockpitQuestionNotifications.category, CockpitQuestionNotifications.goalWaitCategory,
            CockpitDismissedNotifications.plainCategory, CockpitLimitSwitchOffers.category,
        ]).union(CockpitSessionNotificationActions.allCategories))
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            let detail = error.map { "\($0)" } ?? "none"
            CockpitOrchestrationLog.logger
                .notice("notification permission \(granted, privacy: .public), error \(detail, privacy: .public)")
        }
    }

    /// The question's banner, in its project's thread; a dialog page's options become its buttons.
    func post(
        _ banner: CockpitQuestionBanner,
        completion: @escaping @MainActor (CockpitQuestionBannerPostResult) -> Void,
    ) {
        let question = banner.question
        // Nothing to prepare while the Mac is off; the question stays in the inbox (TC#127).
        guard CockpitNotificationTargets.reachesMac() else {
            completion(.skipped)
            return
        }
        if let project = CockpitNotificationProjects.projectID(of: question.sessionID),
           CockpitProjectSilence.isSilenced(project) {
            CockpitOrchestrationLog.logger
                .notice("question notification held back: project is silent for an hour")
            completion(.skipped)
            return
        }
        let sameSource = bindSource(question)
        prepare()
        let content = Self.content(for: question, rings: banner.rings)
        // Source and session in the log: a banner seen twice can be traced to the reads behind it.
        let trace = "(\(question.source.rawValue), \(banner.rings ? "rings" : "silent"), session "
            + "\(question.sessionID.rawValue.uuidString)) in \(question.project)"
        if CockpitQuestionChoiceNotifications.offersButtons(question) {
            // A dialog page's options, or a question's text options, become the banner's buttons; its category
            // must exist first.
            content.categoryIdentifier = CockpitQuestionChoiceNotifications.categoryIdentifier(for: question)
        }
        let request = UNNotificationRequest(identifier: banner.identifier, content: content, trigger: nil)
        enqueue(request, question: question, trace: trace, sameSource: sameSource, completion: completion)
    }

    private static func content(for question: CockpitQuestion, rings: Bool) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "\(question.asker) braucht dich", bundle: .main)
        content.body = CockpitQuestionChoiceNotifications.body(for: question)
        content.subtitle = question.dialogTitle ?? ""
        content.sound = rings ? .default : nil
        content.threadIdentifier = CockpitSessionNotices.threadIdentifier(question.sessionID)
        content.categoryIdentifier = question.route == .goalWait
            ? CockpitQuestionNotifications.goalWaitCategoryIdentifier
            : question.route == .openOnly
            ? CockpitSessionNotificationActions.sessionCategoryIdentifier
            : CockpitQuestionNotifications.categoryIdentifier
        content.userInfo = CockpitQuestionNotifications.userInfo(for: question)
        content.userInfo[CockpitDismissedNotifications.tokenKey] = CockpitDismissedNotifications.token(for: question)
        return content
    }

    private func enqueue(
        _ request: UNNotificationRequest, question: CockpitQuestion, trace: String,
        sameSource: @escaping @MainActor () -> Bool,
        completion: @escaping @MainActor (CockpitQuestionBannerPostResult) -> Void,
    ) {
        queue.enqueue(request.identifier) { [weak self] isLatest in
            guard let self, isLatest(), isCurrent(question), sameSource() else {
                completion(.skipped)
                return
            }
            if CockpitQuestionChoiceNotifications.offersButtons(question) {
                await CockpitQuestionChoiceNotifications.register(question)
            }
            // Permission/category registration may have awaited while the user answered.
            guard isLatest(), isCurrent(question), sameSource() else {
                completion(.skipped)
                return
            }
            let result = await Self.add(request, trace: trace)
            // An add already submitted to macOS cannot be recalled synchronously. Reconcile
            // its completion before the queued replacement/withdrawal can touch this identifier.
            if !isLatest() || !isCurrent(question) || !sameSource() {
                if result == .accepted {
                    Self.remove(request.identifier)
                }
                completion(.skipped)
            } else {
                completion(result)
            }
        }
    }

    func withdraw(_ identifiers: [String]) {
        for identifier in identifiers {
            queue.enqueue(identifier) { _ in Self.remove(identifier) }
        }
    }

    private static func remove(_ identifier: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    /// Native completion, rather than submission, orders the next withdrawal/replacement. Held back
    /// while notifications on the Mac are off (`skipped`): the question still stands in the inbox.
    private static func add(_ request: UNNotificationRequest, trace: String) async -> CockpitQuestionBannerPostResult {
        await withCheckedContinuation { (continuation: CheckedContinuation<CockpitQuestionBannerPostResult, Never>) in
            let submitted = CockpitNotificationTargets.add(request) { error in
                let result = error.map { "failed: \($0)" } ?? "posted"
                CockpitOrchestrationLog.logger
                    .notice("question notification \(result, privacy: .public) \(trace, privacy: .public)")
                continuation.resume(returning: error == nil ? .accepted : .failed)
            }
            if !submitted {
                continuation.resume(returning: .skipped)
            }
        }
    }

    func delivered() async -> [CockpitStaleQuestionNotifications.Banner] {
        await UNUserNotificationCenter.current().deliveredNotifications().map { notification in
            CockpitStaleQuestionNotifications.Banner(
                identifier: notification.request.identifier,
                questionID: notification.request.content.userInfo[CockpitQuestionNotifications.questionKey] as? String,
                date: notification.date,
            )
        }
    }
}

extension CockpitQuestionCenter {
    static func noticeKey(_ question: CockpitQuestion) -> String {
        question.choices.isEmpty ? question.id : question.id + "|" + CockpitQuestionChoiceNotifications
            .pageKey(of: question)
    }
}
