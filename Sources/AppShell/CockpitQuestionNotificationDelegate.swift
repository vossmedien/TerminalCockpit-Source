import CoreDomain
import Foundation
import UserNotifications

enum CockpitQuestionNotifications {
    static let categoryIdentifier = "cockpit.question"
    /// A Claude goal the Cockpit paused: "Fortsetzen" is the answer this banner can give.
    static let goalWaitCategoryIdentifier = "cockpit.question.goal-wait"
    static let replyAction = "cockpit.question.reply"
    /// The question the banner shows now; a reply and a button go to it.
    static let questionKey = "questionID"
    static let sessionKey = "sessionID"
    /// The option whose label ends in "(Recommended)" or "(Empfohlen)", for the recommendation button.
    static let recommendedChoiceKey = "recommendedChoice"
    /// When the question's instance began (`CockpitQuestion.askedAt`), where it is known.
    static let instanceKey = "askedAt"
    static let sessionIdentifierPrefix = "cockpit.question.session."

    /// One banner per session: a new or changed question of the session replaces the one delivered
    /// under this identifier instead of adding a second banner. Earlier banners carry their question's
    /// ID as identifier; the sweep takes them.
    static func identifier(for sessionID: SessionID) -> String {
        sessionIdentifierPrefix + sessionID.rawValue.uuidString
    }

    @MainActor
    static func userInfo(for question: CockpitQuestion) -> [String: Any] {
        var info: [String: Any] = [questionKey: question.id, sessionKey: question.sessionID.rawValue.uuidString]
        info[instanceKey] = question.askedAt?.timeIntervalSince1970
        info["occurrenceID"] = question.occurrenceID
        if case let .codexAsync(itemID) = question.route {
            info["nativeQuestionItemID"] = itemID
        } else if case let .delegation(id) = question.route {
            info["delegationID"] = id
        }
        if let recommended = CockpitQuestionChoiceNotifications.recommendedChoice(in: question) {
            info[recommendedChoiceKey] = recommended.number
        }
        if let page = question.apiQuestionPageKey {
            info[CockpitQuestionChoiceNotifications.pageKey] = page
        } else if !question.choices.isEmpty {
            info[CockpitQuestionChoiceNotifications.pageKey] = CockpitQuestionChoiceNotifications.pageKey(of: question)
        }
        let answers = CockpitQuestionChoiceNotifications.textAnswers(of: question)
        if !answers.isEmpty {
            info[CockpitQuestionChoiceNotifications.textAnswersKey] = answers
        }
        return info
    }

    /// The free-text answer of a question's banner; one object, so every category offers the same.
    static var replyTextAction: UNTextInputNotificationAction {
        UNTextInputNotificationAction(
            identifier: replyAction,
            title: String(localized: "Antworten", bundle: .main),
            textInputButtonTitle: String(localized: "Senden", bundle: .main),
            textInputPlaceholder: String(localized: "Deine Antwort", bundle: .main),
        )
    }

    static var category: UNNotificationCategory {
        UNNotificationCategory(
            identifier: categoryIdentifier,
            actions: [
                replyTextAction,
                CockpitSessionNotificationActions.snoozeNotificationAction,
            ] + CockpitSessionNotificationActions.actions,
            intentIdentifiers: [],
            options: [.customDismissAction],
        )
    }

    /// Four at most: answer, continue the paused goal, remind later, or silence the project.
    static var goalWaitCategory: UNNotificationCategory {
        UNNotificationCategory(
            identifier: goalWaitCategoryIdentifier,
            actions: [
                replyTextAction,
                UNNotificationAction(
                    identifier: CockpitSessionNotificationActions.continueAction,
                    title: String(localized: "Fortsetzen", bundle: .main), options: [],
                ),
                CockpitSessionNotificationActions.snoozeNotificationAction,
                CockpitSessionNotificationActions.silenceNotificationAction,
            ],
            intentIdentifiers: [],
            options: [.customDismissAction],
        )
    }
}

/// Routes notification replies and clicks back into the Cockpit window.
@MainActor
final class CockpitQuestionNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = CockpitQuestionNotificationDelegate()
    /// Question, text and the dialog page the banner was made for (nil for other questions).
    var reply: ((String, String, String?) -> Void)?
    var open: ((String) -> Void)?
    var openSession: ((SessionID) -> Void)?
    var switchLimitedAccount: ((UUID) -> Void)?
    /// "Ziel beenden" or "Session stoppen" on a session's banner (`CockpitSessionNotificationActions`).
    var endSession: ((CockpitSessionNotificationActions.Kind, SessionID, Date) -> Void)?
    /// "Zurückstellen (1 Std.)": put this question off for an hour (`CockpitQuestionSnoozeStore`).
    var snooze: ((String) -> Void)?
    /// "1 h stumm": no new banner of this project for an hour.
    var silence: ((SessionID) -> Void)?
    /// "Fortsetzen" on a paused or limit-stopped session.
    var continueSession: ((SessionID) -> Void)?
    /// "Abnehmen" on a worker's report to its lead: open the app at the lead's acceptance.
    var acceptReport: ((SessionID, String) -> Void)?
    /// "Änderungen anfordern": the lead session, its delegation and the finding's text.
    var requestChanges: ((SessionID, String, String) -> Void)?
    /// A banner button of a dialog page: question, option number, page.
    var choose: ((String, Int, String?) -> Void)?
    /// Available only during the synchronous legacy callback. The receiving handler copies it
    /// before starting a Task; a delayed/unbound callback fails closed instead of borrowing metadata.
    private(set) var responseBinding: CockpitQuestionNotificationBinding?

    func route(_ binding: CockpitQuestionNotificationBinding, action: String, text: String?) {
        let previous = responseBinding
        responseBinding = binding
        defer { responseBinding = previous }
        let prefix = CockpitQuestionChoiceNotifications.chooseActionPrefix
        if action.hasPrefix(prefix), let number = Int(action.dropFirst(prefix.count)) {
            choose?(binding.questionID, number, binding.page)
        } else if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reply?(binding.questionID, text, binding.page)
        } else {
            open?(binding.questionID)
        }
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter, willPresent _: UNNotification,
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    ) async {
        let info = response.notification.request.content.userInfo
        if response.actionIdentifier == UNNotificationDismissActionIdentifier {
            // Closed with ✕: the same banner does not come back (`CockpitDismissedNotifications`).
            if let token = info[CockpitDismissedNotifications.tokenKey] as? String {
                await MainActor.run { CockpitDismissedNotifications.markDismissed(token) }
            }
            return
        }
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let value = info["completionSessionID"] as? String, let uuid = UUID(uuidString: value) {
            await MainActor.run { openSession?(SessionID(rawValue: uuid)) }
            return
        }
        if response.actionIdentifier == CockpitLimitSwitchOffers.actionIdentifier,
           response.notification.request.content.categoryIdentifier == CockpitLimitSwitchOffers.categoryIdentifier,
           let value = info[CockpitLimitSwitchOffers.offerKey] as? String, let id = UUID(uuidString: value) {
            await MainActor.run { switchLimitedAccount?(id) }
            return
        }
        if await handleBannerAction(response, info: info) {
            return
        }
        // Before the question binding: a notice has none, and a stale question still names its session.
        if let kind = CockpitSessionNotificationActions.Kind(rawValue: response.actionIdentifier) {
            guard let session = CockpitSessionNotificationActions.session(of: info) else { return }
            let notifiedAt = response.notification.date
            await MainActor.run { endSession?(kind, session, notifiedAt) }
            return
        }
        guard let binding = CockpitQuestionNotificationBinding(info) else { return }
        let text = (response as? UNTextInputNotificationResponse)?.userText
        let action = response.actionIdentifier
        await MainActor.run { route(binding, action: action, text: text) }
    }

    /// A text option's button answers with the option's own words, as the card's button does (TC#147).
    private nonisolated func handleTextOption(_ action: String, info: [AnyHashable: Any]) async -> Bool {
        let prefix = CockpitQuestionChoiceNotifications.answerActionPrefix
        guard action.hasPrefix(prefix), let binding = CockpitQuestionNotificationBinding(info),
              let index = Int(action.dropFirst(prefix.count)),
              let answers = info[CockpitQuestionChoiceNotifications.textAnswersKey] as? [String],
              answers.indices.contains(index) else { return false }
        let reply = CockpitQuestionNotifications.replyAction
        await MainActor.run { route(binding, action: reply, text: answers[index]) }
        return true
    }

    /// The buttons of the session, question and report banners beyond answering and ending: true
    /// when `response` was one of them.
    private nonisolated func handleBannerAction(
        _ response: UNNotificationResponse, info: [AnyHashable: Any],
    ) async -> Bool {
        if response.actionIdentifier == CockpitQuestionChoiceNotifications.recommendAction,
           let binding = CockpitQuestionNotificationBinding(info),
           let number = info[CockpitQuestionNotifications.recommendedChoiceKey] as? Int {
            // Exactly the option's own button, so the page is pressed the one way a click is.
            let action = CockpitQuestionChoiceNotifications.chooseAction(for: number)
            await MainActor.run { route(binding, action: action, text: nil) }
            return true
        }
        if await handleTextOption(response.actionIdentifier, info: info) {
            return true
        }
        if response.actionIdentifier == CockpitSessionNotificationActions.snoozeAction,
           let question = info[CockpitQuestionNotifications.questionKey] as? String {
            await MainActor.run { snooze?(question) }
            return true
        }
        if response.actionIdentifier == CockpitSessionNotificationActions.silenceAction,
           let session = CockpitSessionNotificationActions.session(of: info) {
            await MainActor.run { silence?(session) }
            return true
        }
        if response.actionIdentifier == CockpitSessionNotificationActions.continueAction,
           let session = CockpitSessionNotificationActions.session(of: info) {
            await MainActor.run { continueSession?(session) }
            return true
        }
        if response.actionIdentifier == CockpitSessionNotificationActions.acceptReportAction,
           let session = CockpitSessionNotificationActions.session(of: info),
           let delegation = info[CockpitSessionNotificationActions.reportDelegationKey] as? String {
            await MainActor.run { acceptReport?(session, delegation) }
            return true
        }
        if response.actionIdentifier == CockpitSessionNotificationActions.changesReportAction,
           let session = CockpitSessionNotificationActions.session(of: info),
           let delegation = info[CockpitSessionNotificationActions.reportDelegationKey] as? String {
            let text = (response as? UNTextInputNotificationResponse)?.userText ?? ""
            await MainActor.run { requestChanges?(session, delegation, text) }
            return true
        }
        return false
    }
}
