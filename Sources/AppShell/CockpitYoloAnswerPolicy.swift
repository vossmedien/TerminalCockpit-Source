import CoreDomain
import Foundation
import OrchestrationFeature

/// Who picks a question up before YOLO's answer chain does (W10). Only the timing depends on it: an
/// owner who can answer keeps the whole grace, one who cannot (a stopped lead, a paused orchestrator)
/// only the short one. An external requester keeps its acceptance; answering questions falls to the
/// chain after the grace like for anybody else.
enum CockpitYoloAnswerOwner: Equatable {
    case lead
    case external
    case coordinator
    case user
    case unavailable(String)

    var label: String {
        switch self {
        case .lead: String(localized: "Lead", bundle: .main)
        case .external: String(localized: "externer Auftraggeber", bundle: .main)
        case .coordinator: String(localized: "Orchestrator", bundle: .main)
        case .user: String(localized: "du", bundle: .main)
        case let .unavailable(reason): reason
        }
    }
}

/// What YOLO's answer chain does with one open question.
enum CockpitYoloAnswerVerdict: Equatable {
    /// Protected ground or a real decision of the user's: never answered automatically; the question
    /// stays on the user's desk, which rings once on the Mac, the iPhone and in Pling.
    case critical(String)
    /// A kind only the user or the terminal answers (grants, checkboxes, failure cards, goal waits,
    /// a tool approval YOLO declined): unchanged, as before.
    case userOnly
    /// The owner still has time.
    case wait(until: Date)
    /// Answer with `text`; `choice` and `reason` go into the visible record.
    case answer(text: String, choice: String, reason: String)
}

/// The user's decision of 26.11.2026: with YOLO on, every question that is not critical is answered,
/// also from sessions an external requester started and while the lead is stopped or the orchestrator
/// paused. The owner goes first; after the grace the chain answers with the best offered option. What
/// is critical (`criticalReason`) never is: it stays with the user. Pure, so every path is testable.
enum CockpitYoloAnswerPolicy {
    static let defaultGrace: TimeInterval = 10 * 60
    /// A stopped lead or a paused orchestrator will not answer; the user still gets a short look.
    static let unavailableOwnerGrace: TimeInterval = CockpitQuestionGate.coordinatorTurn
    /// Minutes, kept in the Cockpit's own defaults (`UserDefaults.cockpit`); unset is 10.
    static let graceKey = "cockpit.yolo.answerGraceMinutes"

    static func grace(_ defaults: UserDefaults = .cockpit) -> TimeInterval {
        let minutes = defaults.integer(forKey: graceKey)
        return minutes > 0 ? TimeInterval(min(minutes, 24 * 60)) * 60 : defaultGrace
    }

    /// For a question that offers no option to choose: the session decides itself within its order.
    static let openAnswer = String(
        localized: """
        Automatische Antwort (YOLO, der Nutzer ist nicht verfügbar): Entscheide nach bestem fachlichen \
        Urteil im Rahmen deines Auftrags und arbeite weiter. Produktion, Deploy, Geld, Zugangsdaten, \
        Veröffentlichung nach außen und das Löschen von Nutzerdaten bleiben beim Nutzer.
        """,
        bundle: .main,
    )

    static func verdict(
        _ question: CockpitQuestion, askedAt: Date, now: Date, owner: CockpitYoloAnswerOwner,
        grace: TimeInterval, publishingStrictly: Bool, screen: String? = nil,
    ) -> CockpitYoloAnswerVerdict {
        // A kind the chain never answers stays as it was, without a notice of its own.
        guard let (text, choice) = answer(for: question, screen: screen) else { return .userOnly }
        if let reason = criticalReason(judgedText(question), publishingStrictly: publishingStrictly) {
            return .critical(reason)
        }
        let wait = if case .unavailable = owner {
            min(grace, unavailableOwnerGrace)
        } else {
            grace
        }
        let due = askedAt.addingTimeInterval(wait)
        guard now >= due else { return .wait(until: due) }
        let minutes = Int((wait / 60).rounded())
        let reason = if case let .unavailable(why) = owner {
            String(localized: "unkritisch; \(why), nach \(minutes) min nicht aufgegriffen", bundle: .main)
        } else {
            String(localized: "unkritisch; \(owner.label) hat nach \(minutes) min nicht geantwortet", bundle: .main)
        }
        return .answer(text: text, choice: choice, reason: reason)
    }

    // MARK: Critical

    /// Why the question stays with the user, or nil. Wider than `OrchestrationProtectedGround`, never
    /// narrower: protected ground, money and credentials, deleting user data, contacting customers or
    /// third parties, and what the session calls a product decision. The reply convention's
    /// "❓ Entscheidung:" line is no such mark: every Claude question at a turn's end carries it.
    static func criticalReason(_ text: String, publishingStrictly: Bool) -> String? {
        if OrchestrationProtectedGround.concerns(text, publishingStrictly: publishingStrictly) {
            return String(
                localized: "geschützter Bereich (Produktion, Deploy, Infrastruktur, main, Veröffentlichung)",
                bundle: .main,
            )
        }
        if OrchestrationYoloPolicy.isSensitive(text) {
            return String(localized: "Geld, Zugangsdaten oder geteilte Branches", bundle: .main)
        }
        let affirmative = OrchestrationYoloPolicy.affirmativeSentences(of: text)
        if affirmative.contains(where: { matches($0, deletingUserData) }) {
            return String(localized: "Löschen von Nutzerdaten", bundle: .main)
        }
        if affirmative.contains(where: { matches($0, contactingOthers) }) {
            return String(localized: "Kommunikation mit Kunden oder Dritten", bundle: .main)
        }
        if matches(text, userDecision) {
            return String(localized: "echte Produkt- oder Nutzerentscheidung", bundle: .main)
        }
        // Judged on the whole text: "nicht installiert" / "not found" are the very words of the block.
        if matches(text, missingTool) {
            return String(localized: "Pflichtwerkzeug fehlt, die Session ist blockiert", bundle: .main)
        }
        return nil
    }

    private static func matches(_ text: String, _ patterns: [String]) -> Bool {
        patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    private static let deletingUserData = [
        #"(?i)(lösch|delete|entfern|remove|wipe|purge|drop|vernicht)\w*\s+(\w+\s+){0,3}"#
            + #"(nutzerdaten|benutzerdaten|kundendaten|user[\s-]?data|personenbezogen|datenbank|database|"#
            + #"konto|konten|account|backup|mails?|postfach|chats?|verlauf|history)"#,
        #"(?i)(nutzerdaten|benutzerdaten|kundendaten|user[\s-]?data|datenbank|database|konto|konten|account|"#
            + #"backup|postfach)\w*\s+(\w+\s+){0,3}(lösch|delete|entfern|remove|wipe|purge|drop|vernicht)"#,
    ]

    private static let contactingOthers = [
        #"(?i)(kunde|kunden|customer|client|dritte|third[\s-]party|support|anwalt|behörde)\w*\s+(\w+\s+){0,4}"#
            + #"(schreib|anschreib|mail|send|kontaktier|contact|antwort|reply|anruf|call|benachrichtig|notify)"#,
        #"(?i)(schreib|mail|send|kontaktier|contact|antwort|reply|benachrichtig|notify)\w*\s+(\w+\s+){0,4}"#
            + #"(kunde|kunden|customer|client|dritte|third[\s-]party|behörde)"#,
    ]

    /// The words a session uses for a decision that is the product owner's, not the work's.
    private static let userDecision = [
        #"(?i)\b(produkt|nutzer)[\s-]?entscheidung\w*"#,
        #"(?i)\b(product|user)[\s-]decisions?\b"#,
    ]

    /// A session blocked on its host (TC#281): a tool, command or dependency it needs is missing there.
    /// No option YOLO picks helps; installing is the user's. A tool merely named, an error in the work
    /// ("der Test für das CLI schlägt fehl", "Fehler im Tool") or a gap in it ("für das CLI fehlt ein Test")
    /// is no such block: "fehlt" counts only on the host, in the PATH, for a mandatory tool or with an install.
    private static let missingTool = [
        #"(?i)\bnicht\s+installiert\b|(\bnot|n't)\s+installed\b"#,
        #"(?i)\b(fehlt|fehlen|missing)\b(\s+\S+){0,3}?\s+(auf|on)\s+(diesem|dem|this|the)\s+"#
            + #"(rechner|host|mac|maschine|machine|system)\b"#,
        #"(?i)\b(fehlt|fehlen|missing)\b(\s+\S+){0,2}?\s+(im|in|from)\s+(the\s+)?path\b"#,
        #"(?i)\bpflicht(werkzeug|tool)\w*\W+(\S+\s+){0,4}?(fehl(t|en)|nicht\s+(installiert|vorhanden|gefunden))\b"#,
        #"(?i)\b(werkzeug|tool|befehl|kommando|command|cli|binary|programm)\b\W+(\S+\s+){0,3}?(wurde\s+)?"#
            + #"(nicht\s+gefunden|not\s+found)\b"#,
        #"(?i)`[^`\n]+`\s+(wurde\s+)?(nicht\s+gefunden|not\s+found|fehlt|ist\s+nicht\s+installiert)\b"#,
        #"(?i)\b(fehlt|fehlen|missing)\b[^?\n]{0,80}\binstall"#,
        #"(?i)\b(command\s+not\s+found|befehl\s+nicht\s+gefunden)\b"#,
    ]

    /// Everything the question asks and offers. A dialog the CLI declared is judged by its own words:
    /// its text, its steps with their options and details, and what the session wrote in the turn
    /// that opened it; never by the screen around it, which changes with every read (#160: a lead's
    /// note about another tile's deploy above an uncritical dialog made it "critical" for one read,
    /// the next read answered it). A selection without a declared dialog is judged with the lines it
    /// sits under, without the terminal's frame.
    static func judgedText(_ question: CockpitQuestion) -> String {
        var parts = [question.completeText]
        if let dialog = question.dialog {
            parts.append(question.askingTurnText ?? "")
            for step in dialog.steps {
                parts.append(step.question)
                parts += step.options.flatMap { [$0.label, $0.detail ?? ""] }
            }
        } else {
            parts += [withoutTerminalFrame(question.choiceContext), question.readableChoicePrompt ?? ""]
            parts += question.choices.map(\.label)
        }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// The screen's lines without what only frames them: rules, a title or status line set in a rule
    /// ("──── Terminal Cockpit · Claude · Opus 5.5 · main ─"), and the list's key hints. What is to be
    /// approved stays whole.
    static func withoutTerminalFrame(_ screen: String) -> String {
        screen.split(separator: "\n", omittingEmptySubsequences: false).compactMap { line -> String? in
            let row = line.trimmingCharacters(in: CharacterSet(charactersIn: " │┃"))
            guard !row.isEmpty, !isFrameRow(row) else { return nil }
            return row
        }.joined(separator: "\n")
    }

    private static func isFrameRow(_ row: String) -> Bool {
        let isRule: (Character) -> Bool = { ("\u{2500}" ... "\u{257F}").contains($0) }
        let rule = row.prefix { isRule($0) || $0 == " " }
        return rule.filter(isRule).count >= 3 && row.last.map(isRule) == true
            || row.hasPrefix("Enter to select ·") || row.hasPrefix("Esc to cancel")
            || row.contains("enter submit") && row.contains("esc dismiss")
    }

    // MARK: Answer

    /// The answer the chain would give, or nil for a kind it leaves to the user.
    static func answer(for question: CockpitQuestion, screen: String? = nil) -> (text: String, choice: String)? {
        if question.origin == .delegation || question.origin == .hiddenList
            || ClaudeComputerUsePrompt.isGrant(question) || question.choices.contains(where: \.isCheckbox) {
            return nil
        }
        switch question.route {
        case .terminal, .codexAsync:
            // A prose question with several parts offers no single click; the session decides itself.
            guard let best = bestOption(question.answerOptions) else {
                return (openAnswer, String(localized: "selbst entscheiden", bundle: .main))
            }
            return (best, best)
        case .openOnly:
            // Only an agent's own question form; a tool approval YOLO declined stays with the user.
            guard AgentQuestionForm.leavesToUser(question, screen: screen) else { return nil }
            return dialogAnswer(question)
        case .orchestration, .delegation, .goalWait:
            // The coordinator's escalation is the user's by its own rules; worker approvals and goal
            // waits have their own ways.
            return nil
        }
    }

    /// The option for the page on screen; a dialog of several pages is answered page by page, each
    /// page a new instance (`CockpitYoloAnswerLedger.key`). A multi-select page stays with the user.
    private static func dialogAnswer(_ question: CockpitQuestion) -> (text: String, choice: String)? {
        if let dialog = question.dialog, case let .step(index)? = question.dialogPage {
            // A multi-select page later on stays the user's: the chain does not start what it cannot end.
            guard !dialog.steps[index...].contains(where: \.multiSelect),
                  let best = bestOption(dialog.steps[index].options.map(\.label)) else { return nil }
            return (best, best)
        }
        guard !question.dialogPageUnknown, let best = bestOption(question.answerOptions) else { return nil }
        return (best, best)
    }

    /// The recommended option where one says so, else the first (recommended first by the reply rules);
    /// one marked as not recommended never.
    static func bestOption(_ options: [String]) -> String? {
        let offered = options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            .filter { option in
                !["nicht empfohlen", "not recommended"].contains(where: option.lowercased().contains)
            }
        let lowered = offered.map { $0.lowercased() }
        let marked = lowered.firstIndex { option in ["(recommended)", "(empfohlen)"].contains(where: option.contains) }
        let named = lowered.firstIndex { option in ["empfohlen", "recommended"].contains(where: option.contains) }
        return (marked ?? named).map { offered[$0] } ?? offered.first
    }
}
