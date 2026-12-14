import CompanionAPI
import Foundation
import UserNotifications

/// A notification for a terminal dialog page carries its options as buttons ("2 · Bier"): the
/// page is answered right in the banner, and the Mac presses the option only on that page.
@MainActor
enum CockpitQuestionChoiceNotifications {
    nonisolated static let chooseActionPrefix = "cockpit.choose."
    nonisolated static let recommendAction = "cockpit.choose.recommended"
    /// A button of an option the question names in its words: answers with that option's text (TC#147).
    nonisolated static let answerActionPrefix = "cockpit.answer."
    /// The answers behind those buttons, in their order; the banner carries them, the page key stays.
    nonisolated static let textAnswersKey = "textAnswers"
    static let pageKey = "pageKey"
    private static let categoryPrefix = "cockpit.choice."
    /// macOS shows four buttons; a page fills them with its options and the one reply action it needs.
    static let visibleActions = 4
    private static let recommendationSuffixes = ["(recommended)", "(empfohlen)"]

    static func categoryIdentifier(for question: CockpitQuestion) -> String {
        let options = question.choices.isEmpty ? textAnswers(of: question).joined(separator: "\n") : ""
        return categoryPrefix + CompanionQuestion.stableID(for: question.id + "|" + pageKey(of: question) + options)
    }

    /// Whether the banner carries its own buttons: a dialog page's options or a question's text options.
    static func offersButtons(_ question: CockpitQuestion) -> Bool {
        !question.choices.isEmpty || !textAnswers(of: question).isEmpty
    }

    /// The text options a banner offers as buttons, where a typed answer reaches the session.
    static func textAnswers(of question: CockpitQuestion) -> [String] {
        guard question.choices.isEmpty else { return [] }
        switch question.route {
        case .terminal, .orchestration, .codexAsync: return question.textChoices.map(\.answer)
        case .openOnly, .delegation, .goalWait: return []
        }
    }

    static func pageKey(of question: CockpitQuestion) -> String {
        TerminalChoicePage.key(prompt: question.choicePrompt, options: question.choices)
    }

    /// The ordinary option button's identifier: the recommendation presses exactly this one.
    nonisolated static func chooseAction(for number: Int) -> String {
        chooseActionPrefix + String(number)
    }

    /// The option the page recommends: exactly its label's suffix counts, case aside. No suffix,
    /// no recommendation button — a guess would press an option the page did not name.
    static func recommendedChoice(in question: CockpitQuestion) -> TerminalChoice? {
        guard !question.choices.contains(where: \.isCheckbox) else { return nil }
        return question.choices.first { choice in
            guard choice.number != TerminalChoice.advance.number else { return false }
            let label = choice.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return recommendationSuffixes.contains { label.hasSuffix($0) }
        }
    }

    /// The options first (at most three), then free text where the page takes it, else "Später
    /// erinnern". A recommended option moves into its own first button, so the page shows it exactly
    /// once. A multi-select page ticks one box per banner, so it offers "Weiter" and the reminder;
    /// ticking happens in the card.
    static func category(for question: CockpitQuestion) -> UNNotificationCategory {
        UNNotificationCategory(
            identifier: categoryIdentifier(for: question), actions: actions(for: question),
            intentIdentifiers: [], options: [.customDismissAction],
        )
    }

    private static func actions(for question: CockpitQuestion) -> [UNNotificationAction] {
        if question.choices.isEmpty, !textAnswers(of: question).isEmpty {
            return textActions(for: question)
        }
        if question.choices.contains(where: \.isCheckbox) {
            let advance = question.choices.filter { $0.number == TerminalChoice.advance.number }.map(option)
            return advance + [CockpitSessionNotificationActions.snoozeNotificationAction]
        }
        let recommended = recommendedChoice(in: question)
        var actions = [UNNotificationAction]()
        if recommended != nil {
            actions.append(UNNotificationAction(
                identifier: recommendAction,
                title: String(localized: "Mit Empfehlung fortfahren", bundle: .main), options: [],
            ))
        }
        let offered = question.choices.filter {
            $0.number != TerminalChoice.advance.number && $0.number != recommended?.number
        }
        // One slot stays for the page's reply or reminder: three options at most.
        actions += offered.prefix(recommended == nil ? 3 : 2).map(option)
        actions.append(question.freeTextChoice == nil
            ? CockpitSessionNotificationActions.snoozeNotificationAction
            : CockpitQuestionNotifications.replyTextAction)
        return Array(actions.prefix(visibleActions))
    }

    /// Three options at most, then free text. macOS cuts long button titles itself, so a button names
    /// its option briefly; the banner's text and the card show it whole.
    private static func textActions(for question: CockpitQuestion) -> [UNNotificationAction] {
        let options = question.textChoices.prefix(visibleActions - 1).enumerated().map { index, choice in
            UNNotificationAction(
                identifier: answerActionPrefix + String(index), title: "\(choice.key) · \(buttonTitle(choice.label))",
                options: [],
            )
        }
        return options + [CockpitQuestionNotifications.replyTextAction]
    }

    /// The option's first words, up to a button's width; the whole option stays in the banner's body.
    nonisolated static func buttonTitle(_ label: String, limit: Int = 32) -> String {
        guard label.count > limit else { return label }
        var title = ""
        for word in label.split(separator: " ") {
            guard title.count + word.count + 1 <= limit else { break }
            title += (title.isEmpty ? "" : " ") + word
        }
        return (title.isEmpty ? String(label.prefix(limit)) : title) + " …"
    }

    private static func option(_ choice: TerminalChoice) -> UNNotificationAction {
        UNNotificationAction(
            identifier: chooseActionPrefix + "\(choice.number)",
            title: choice.number == TerminalChoice.advance.number
                ? "→ \(choice.label)" : "\(choice.number) · \(choice.plainLabel)",
            options: [],
        )
    }

    private static var registering: Task<Void, Never>?

    /// The categories every registration keeps. Each write replaces the whole set: the limit switch's
    /// "Konto wechseln" lost its category at the first question page (TC#118 review).
    static var fixedCategories: Set<UNNotificationCategory> {
        Set([
            CockpitQuestionNotifications.category, CockpitQuestionNotifications.goalWaitCategory,
            CockpitDismissedNotifications.plainCategory, CockpitLimitSwitchOffers.category,
        ]).union(CockpitSessionNotificationActions.allCategories)
    }

    /// Registers the page's category next to the fixed one. One registration at a time (the
    /// categories are read, changed and written back); pages whose banners are still shown keep
    /// theirs, the same page is replaced, not doubled.
    static func register(_ question: CockpitQuestion) async {
        let previous = registering
        let task = Task { @MainActor in
            await previous?.value
            let center = UNUserNotificationCenter.current()
            let current = await center.notificationCategories()
            let shown = await Set(center.deliveredNotifications().map(\.request.content.categoryIdentifier))
            let new = category(for: question)
            let kept = current.filter { $0.identifier.hasPrefix(categoryPrefix) && shown.contains($0.identifier) }
                .filter { $0.identifier != new.identifier }
            center.setNotificationCategories(Set(kept).union(fixedCategories).union([new]))
        }
        registering = task
        await task.value
    }

    /// The options below the ask, so the banner reads like the card.
    /// A declared dialog asks its step on screen, with each option's description; anything else
    /// is its text with the options below.
    static func body(for question: CockpitQuestion) -> String {
        let options = question.choices.map { choice in
            choice.number == TerminalChoice.advance.number
                ? "→ \(choice.label)"
                : "\(choice.number). \(choice.plainLabel)" + (question.detail(of: choice).map { " – " + $0 } ?? "")
        }
        let text = question.dialog == nil ? question.question : question.presentedText.ask
        // Answers read from the words or suggested are no part of the text; the banner lists them whole.
        let offered = question.choices.isEmpty && question.showsSuggestedChoices && !textAnswers(of: question).isEmpty
            ? question.textChoices.map { "\($0.key). \($0.label)" } : []
        let lines = options + offered
        return lines.isEmpty ? text : text + "\n" + lines.joined(separator: "\n")
    }
}
