import CoreDomain
import Foundation

/// Decides which open questions YOLO mode may confirm with "ja": only clear yes/no questions,
/// never a choice, a text or credentials, and with the guard nothing about money.
enum OrchestrationYoloPolicy {
    static let answer = "ja"

    static func confirms(_ question: CockpitQuestion, in settings: OrchestrationSettings) -> Bool {
        guard settings.confirmsYesNoAutomatically else { return false }
        if settings.yoloKeepsSensitiveQuestions, isSensitive(question.question) {
            return false
        }
        switch question.route {
        case .delegation:
            // A worker approval is a yes/no decision by construction.
            return !asksForCredentials(question.question)
        case .orchestration, .terminal:
            return isYesNoQuestion(question.question)
        case .openOnly, .goalWait, .codexAsync:
            // Approval dialogs need the terminal itself; a typed "ja" would not answer them. A goal
            // paused for waiting needs what the session waits for, not a yes.
            return false
        }
    }

    /// An approval the terminal shows as a selection ("❯ 1. Yes, proceed"): YOLO takes the first
    /// option when it agrees, unless the guard finds money, credentials or a push in what is to
    /// be approved.
    static func approval(_ question: CockpitQuestion, in settings: OrchestrationSettings) -> TerminalChoice? {
        guard settings.confirmsYesNoAutomatically, isTerminalApproval(question), let first = question.choices.first
        else { return nil }
        if settings.yoloKeepsSensitiveQuestions,
           isSensitive(question.question) || isSensitive(question.choiceContext) {
            return nil
        }
        return first
    }

    /// Codex's slow-response notice is a status choice, not a request to change models.
    /// Only the exact three-option dialog may be dismissed automatically.
    static func extraThoughtKeepWaiting(_ question: CockpitQuestion) -> TerminalChoice? {
        guard question.route == .openOnly,
              question.choiceContext.localizedCaseInsensitiveContains("Giving this request a little extra thought"),
              question.choices.count == 3 else { return nil }
        let expected = ["Retry with a faster model", "Dismiss and keep waiting", "Learn more"]
        let labels = question.choices.map { $0.plainLabel.lowercased() }
        let expectedLabels = expected.map { $0.lowercased() }
        guard question.choices.map(\.number) == [1, 2, 3],
              labels == expectedLabels
        else { return nil }
        return question.choices[1]
    }

    /// The shape of a terminal approval, whatever it approves: its first option is number 1 and agrees,
    /// and no agent asks it through its question tool. An agent's question with a first option "Ja"
    /// has the same shape, so its origin and form decide (`AgentQuestionForm`), never its words.
    static func isTerminalApproval(_ question: CockpitQuestion) -> Bool {
        guard let first = question.choices.first, !AgentQuestionForm.asks(question) else { return false }
        return first.number == 1 && isAgreement(first.label)
    }

    static func isAgreement(_ label: String) -> Bool {
        let word = label.lowercased().split(whereSeparator: { !$0.isLetter }).first.map(String.init) ?? ""
        return agreements.contains(word)
    }

    private static let agreements: Set<String> = [
        "yes", "ja", "allow", "approve", "proceed", "continue", "accept", "erlauben", "zulassen", "freigeben",
        "fortfahren", "weiter", "übernehmen", "ok", "okay",
    ]

    /// The last question in the text asks for yes or no, not for a choice or a text.
    static func isYesNoQuestion(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if explicitYesNoMarkers.contains(where: lowered.contains) {
            return true
        }
        guard let question = lastQuestion(in: lowered), !offersOptions(lowered), !asksForCredentials(lowered)
        else { return false }
        if question.contains(" oder "), !question.contains(" oder nicht") {
            return false
        }
        let firstWord = question.split(whereSeparator: { !$0.isLetter && $0 != "'" }).first.map(String.init) ?? ""
        return yesNoOpeners.contains(firstWord)
    }

    /// Money, credentials or shared branches come up in a sentence that asks for them; a
    /// sentence that rules them out ("keine Käufe", "never enter the 2FA code") does not count.
    static func isSensitive(_ text: String) -> Bool {
        affirmativeSentences(of: text).contains { sentence in
            sensitiveTerms.contains(where: sentence.contains) || credentialTerms.contains(where: sentence.contains)
        }
    }

    static func affirmativeSentences(of text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { ".!?;\n".contains($0) })
            .map { " " + $0.trimmingCharacters(in: .whitespaces) + " " }
            .filter { sentence in !negations.contains(where: sentence.contains) }
    }

    private static func asksForCredentials(_ text: String) -> Bool {
        affirmativeSentences(of: text).contains { sentence in credentialTerms.contains(where: sentence.contains) }
    }

    private static let negations = [
        " nicht ", " kein", " keine ", " niemals ", " nie ", " ohne ", " verboten", "nicht-ziel", "non-goal",
        " no ", " not ", " never ", " don't ", " do not ", " without ", " avoid ", " must not ",
    ]

    /// The sentence that ends with the last question mark.
    private static func lastQuestion(in text: String) -> String? {
        guard let mark = text.lastIndex(of: "?") else { return nil }
        let head = text[..<mark]
        let start = head.lastIndex(where: { ".!?\n:".contains($0) }).map { head.index(after: $0) } ?? head.startIndex
        let sentence = head[start...].trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return sentence.isEmpty ? nil : sentence
    }

    /// Numbered or lettered options mean the user has to pick, not to agree.
    private static func offersOptions(_ text: String) -> Bool {
        text.range(of: #"(^|\n|\s)(\(?[1-9a-c][\).]|option [a-c1-9])\s"#, options: .regularExpression) != nil
    }

    private static let explicitYesNoMarkers = ["(ja/nein)", "[ja/nein]", "(j/n)", "[j/n]", "(y/n)", "[y/n]"]

    private static let yesNoOpeners: Set<String> = [
        "darf", "dürfen", "soll", "sollen", "sollte", "kann", "können", "könnte", "möchtest", "möchten",
        "willst", "wollen", "ist", "sind", "passt", "stimmt", "geht", "hast", "habe", "bist",
        "okay", "ok", "einverstanden", "freigeben", "weitermachen", "fortfahren", "starten",
        "übernehmen", "bestätigst", "machen", "mache", "legen", "lege", "committe", "committen",
        "should", "shall", "may", "can", "could", "would", "do", "does", "is", "are", "proceed", "continue",
    ]

    private static let sensitiveTerms = [
        "geld", "kosten", "kostenpflichtig", "bezahl", "zahlung", "zahlen", "kauf", "käuf", "payment",
        "purchase", " pay ", "preis", "price", "euro", "€", "dollar", "kreditkarte", "credit card",
        "abonnement", "subscription", "rechnung", "invoice", "guthaben aufladen",
        // Shared branches: a confirmed merge or push lands for everyone and is hard to take back.
        "merge", "mergen", "gemergt", "push", "force",
    ]

    private static let credentialTerms = [
        "passwort", "password", "kennwort", "zugangsdaten", "credential", "api-key", "api key",
        "apikey", "secret", "zwei-faktor", "2fa", "pin ", "anmeldedaten", "login-daten",
    ]
}
