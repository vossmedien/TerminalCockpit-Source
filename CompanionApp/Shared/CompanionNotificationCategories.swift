import CompanionAPI
import Foundation
import UserNotifications

/// Notification categories shared by the app (which handles the actions) and the service
/// extension (which picks the category from the question's route).
enum CompanionNotificationCategories {
    static let questionKey = "questionID"
    static let sessionKey = "sessionID"
    /// Set on a milestone push; it answers nothing and stays when questions are cleared.
    static let milestoneKey = "milestoneID"
    static let replyAction = "companion.reply"
    static let approveAction = "companion.approve"
    static let declineAction = "companion.decline"
    static let openAction = "companion.open"
    /// "companion.choose.2": the option with that number, pressed on the Mac for this page.
    static let chooseActionPrefix = "companion.choose."
    static let pageKey = "pageKey"
    private static let choiceCategoryPrefix = "companion.choice."

    /// Marks the note that a reply from a notification did not go out; it stays until read.
    static let unsentKey = "companion.unsent"
    /// Marks the generic "Eine Session braucht dich."; the app removes it at every sync.
    static let genericKey = "companion.generic"
    static let askedAtKey = "askedAt"
    /// Set on a question that only reports a board ticket (`isTicketQuestion`): its notice is quiet
    /// and the app icon does not count it. Older notices without it keep their sound and count.
    static let boardTicketKey = "boardTicket"
    static let textCategory = "companion.question.text"
    static let decisionCategory = "companion.question.decision"
    static let macOnlyCategory = "companion.question.mac"
    /// A milestone ("Liste erledigt") answered by writing to its session in the app.
    static let milestoneCategory = "companion.milestone"
    static let writeAction = "companion.write"
    /// A board item in "Bitte prüfen": "Passt" or "Noch kaputt" with words (`boardVerdict`, AC-O3).
    static let boardCheckCategory = "companion.question.boardcheck"
    static let boardFitsAction = "companion.board.fits"
    static let boardBrokenAction = "companion.board.broken"

    /// A dialog without free text is answered by choosing in the app; a tap opens it there.
    static func category(for question: CompanionQuestion) -> String {
        if question.acceptsBoardVerdict {
            return boardCheckCategory
        }
        if question.acceptsDecision {
            return decisionCategory
        }
        return question.acceptsTextAnswer ? textCategory : macOnlyCategory
    }

    static var all: Set<UNNotificationCategory> {
        let open = UNNotificationAction(
            identifier: openAction, title: String(localized: "Im Cockpit öffnen"), options: [.foreground],
        )
        let reply = UNTextInputNotificationAction(
            identifier: replyAction, title: String(localized: "Antworten"), options: [],
            textInputButtonTitle: String(localized: "Senden"),
            textInputPlaceholder: String(localized: "Deine Antwort"),
        )
        let approve = UNNotificationAction(
            identifier: approveAction, title: String(localized: "Freigeben"), options: [.authenticationRequired],
        )
        let choose = UNNotificationAction(
            identifier: openAction, title: String(localized: "Auswahl öffnen"), options: [.foreground],
        )
        let decline = UNNotificationAction(
            identifier: declineAction, title: String(localized: "Ablehnen"),
            options: [.authenticationRequired, .destructive],
        )
        let fits = UNNotificationAction(
            identifier: boardFitsAction, title: String(localized: "Passt"), options: [.authenticationRequired],
        )
        let broken = UNTextInputNotificationAction(
            identifier: boardBrokenAction, title: String(localized: "Noch kaputt"), options: [.authenticationRequired],
            textInputButtonTitle: String(localized: "Senden"),
            textInputPlaceholder: String(localized: "Was ist noch kaputt?"),
        )
        return [
            UNNotificationCategory(
                identifier: boardCheckCategory,
                actions: [fits, broken, open],
                intentIdentifiers: [],
            ),
            UNNotificationCategory(identifier: textCategory, actions: [reply, open], intentIdentifiers: []),
            UNNotificationCategory(
                identifier: decisionCategory,
                actions: [approve, decline, open],
                intentIdentifiers: [],
            ),
            UNNotificationCategory(identifier: macOnlyCategory, actions: [choose], intentIdentifiers: []),
            // Opens the session ready to write; its instruction still goes through the confirmation card.
            UNNotificationCategory(
                identifier: milestoneCategory,
                actions: [
                    UNNotificationAction(
                        identifier: writeAction, title: String(localized: "Antworten"), options: [.foreground],
                    ),
                ],
                intentIdentifiers: [],
            ),
        ]
    }

    /// A category of its own for a dialog page, its options as buttons ("2 · Bier"), then free
    /// text where the page takes it and "Öffnen". Registered before the notification is shown.
    static func choiceCategory(for question: CompanionQuestion) -> String {
        choiceCategoryPrefix + question.itemID + "." + CompanionQuestion.stableID(for: question.pageKey ?? "")
    }

    static func registerChoiceCategory(for question: CompanionQuestion) async {
        guard CompanionNotificationPrivacy.previewsEnabled, question.offersChoices else { return }
        let identifier = choiceCategory(for: question)
        let choices = question.choices ?? []
        // A multi-select page ticks one box per banner: only "Weiter" here, ticking in the app.
        let multiSelect = choices.contains { $0.label.hasPrefix("[") }
        let buttons = multiSelect ? choices
            .filter { $0.number == 0 } : Array(choices.filter { $0.number != 0 }.prefix(4))
        let options = buttons.map { choice in
            UNNotificationAction(
                identifier: chooseActionPrefix + "\(choice.number)",
                title: choice.number == 0 ? "→ \(choice.label)" : "\(choice.number) · \(choice.label)",
                options: [.authenticationRequired],
            )
        }
        let base = all.first { $0.identifier == textCategory }?.actions ?? []
        let extra = question.acceptsTextAnswer && !multiSelect ? base : base.filter { $0.identifier == openAction }
        let category = UNNotificationCategory(identifier: identifier, actions: options + extra, intentIdentifiers: [])
        let center = UNUserNotificationCenter.current()
        let kept = await keptCategories(replacing: identifier)
        guard CompanionNotificationPrivacy.previewsEnabled else {
            center.setNotificationCategories(kept)
            return
        }
        center.setNotificationCategories(kept.union([category]))
    }

    /// The fixed categories plus the pages whose notifications are still shown; the same page is
    /// replaced, not doubled. Also used at launch, so shown dialog notifications keep their buttons.
    static func keptCategories(replacing identifier: String? = nil) async -> Set<UNNotificationCategory> {
        let center = UNUserNotificationCenter.current()
        let current = await center.notificationCategories()
        let notifications = await center.deliveredNotifications()
        if !CompanionNotificationPrivacy.previewsEnabled {
            await redactExisting(notifications, center: center)
            return all
        }
        let shown = Set(notifications.map(\.request.content.categoryIdentifier))
        let pages = current.filter {
            $0.identifier.hasPrefix(choiceCategoryPrefix) && shown.contains($0.identifier) && $0
                .identifier != identifier
        }
        return all.union(pages)
    }

    /// Applies privacy at every sender, including the app's generic-push replacement path.
    static func apply(
        _ question: CompanionQuestion, to content: UNMutableNotificationContent,
        preferences: UserDefaults? = UserDefaults(suiteName: CompanionNotificationPrivacy.groupID),
    ) {
        content.userInfo = [
            questionKey: question.questionID, sessionKey: question.sessionID.uuidString,
            askedAtKey: question.askedAt.timeIntervalSince1970,
            CompanionNotificationPrivacy.occurrenceKey: CompanionNotificationPrivacy.occurrenceID(question),
        ]
        if let page = question.pageKey {
            content.userInfo[pageKey] = page
        }
        content.threadIdentifier = question.sessionID.uuidString
        content.interruptionLevel = question.isTimeSensitive ? .timeSensitive : .active
        if question.isTicketQuestion {
            // Listed in Notification Center, never rings or interrupts; answered in its issue.
            content.userInfo[boardTicketKey] = true
            content.sound = nil
            content.interruptionLevel = .passive
        }
        content.attachments = []
        guard let preferences, CompanionNotificationPrivacy.allowsPreviews(in: preferences) else {
            redact(content, milestone: false)
            return
        }
        content.title = String(localized: "\(question.project) braucht dich")
        content.subtitle = question.stepTitle ?? ""
        let ask = NotificationPlainText.from(question.ask)
        let options = (question.choices ?? []).prefix(4).map { "\($0.number). \($0.label)" }
        content.body = options.isEmpty ? ask : ask + "\n" + options.joined(separator: "\n")
        content.categoryIdentifier = question.offersChoices ? choiceCategory(for: question) : category(for: question)
    }

    static func apply(
        _ milestone: CompanionMilestone, to content: UNMutableNotificationContent,
        preferences: UserDefaults? = UserDefaults(suiteName: CompanionNotificationPrivacy.groupID),
    ) {
        content.userInfo = [
            milestoneKey: milestone.milestoneID, sessionKey: milestone.sessionID.uuidString,
            CompanionNotificationPrivacy.occurrenceKey: CompanionNotificationPrivacy.occurrenceID(milestone),
        ]
        content.threadIdentifier = milestone.sessionID.uuidString
        content.interruptionLevel = .active
        content.attachments = []
        guard let preferences, CompanionNotificationPrivacy.allowsPreviews(in: preferences) else {
            redact(content, milestone: true)
            return
        }
        content.categoryIdentifier = milestoneCategory
        content.title = milestone.title
        content.subtitle = ""
        content.body = milestone.body
    }

    static func genericContent(badge: NSNumber? = nil) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        redact(content, milestone: false)
        content.categoryIdentifier = macOnlyCategory
        content.userInfo = [genericKey: true]
        content.badge = badge
        content.sound = .default
        return content
    }

    private static func redact(_ content: UNMutableNotificationContent, milestone: Bool) {
        content.userInfo.removeValue(forKey: genericKey)
        content.title = String(localized: "Cockpit")
        content.subtitle = ""
        content.body = milestone ? String(localized: "Es gibt Neues im Cockpit.")
            : String(localized: "Eine Session braucht dich.")
        content.attachments = []
        content.categoryIdentifier = milestone ? milestoneCategory : macOnlyCategory
    }

    /// Removes old previews and choice labels on launch after a downgrade to the private default.
    /// Preserve routes, badges and identities; replace notifications silently under their old IDs.
    private static func redactExisting(_ notifications: [UNNotification], center: UNUserNotificationCenter) async {
        for notification in notifications {
            let old = notification.request.content
            let milestone = old.userInfo[milestoneKey] != nil
            guard milestone || old.userInfo[questionKey] != nil,
                  let content = old.mutableCopy() as? UNMutableNotificationContent else { continue }
            redact(content, milestone: milestone)
            guard old.title != content.title || old.subtitle != content.subtitle || old.body != content.body
                || old.categoryIdentifier != content.categoryIdentifier || !old.attachments.isEmpty
                || old.userInfo[genericKey] != nil else { continue }
            content.sound = nil
            content.interruptionLevel = .passive
            try? await center.add(UNNotificationRequest(
                identifier: notification.request.identifier, content: content, trigger: nil,
            ))
        }
    }
}

extension CompanionQuestion {
    /// A board item's question without the verdict buttons: the Mac routes it `macOnly`, the answer
    /// is a comment in the issue. For a valid issue reference this is the Mac's and the web's `boardDecision`.
    var isTicketQuestion: Bool {
        boardIssue != nil && !acceptsBoardVerdict
    }
}
