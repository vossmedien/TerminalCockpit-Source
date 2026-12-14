import CockpitInboxFeature
import CompanionAPI
import CoreDomain
import Foundation

/// Which open question an iPhone answer belongs to, and one mirrored card per terminal dialog.
/// On 13.10.2026 answers were refused as "geändert" or "nicht mehr offen" although the dialog had only
/// been read again: a long question is cut to its last twelve lines, so a tile of another width gave
/// the same page another key, and a selection's question ID carries that cut prompt. Every question of
/// a session also took the screen's options, so the phone showed the same dialog on several cards.
extension TerminalChoicePage {
    /// Whether the page key the phone sent names the page now on screen (`currentPrompt`, `options`).
    /// The options must be the very same, numbers and labels; the question must be the same declared
    /// step, or the same words cut at another line (one prompt ends the other, at least 40 characters).
    static func samePage(
        _ sent: String, currentPrompt: String?, options: [TerminalChoice], dialog: QuestionDialog?,
    ) -> Bool {
        let current = key(prompt: currentPrompt, options: options)
        guard sent != current else { return true }
        let labels = key(prompt: nil, options: options)
        guard !labels.isEmpty, sent.hasSuffix(labels), current.hasSuffix(labels) else { return false }
        let sentPrompt = String(sent.dropLast(labels.count)), shownPrompt = String(current.dropLast(labels.count))
        if let dialog {
            // A declared dialog decides by its steps alone; an unresolved cut never matches by its words.
            let sentPage = step(of: sentPrompt, in: dialog, options: options)
            return sentPage != nil && sentPage == step(of: shownPrompt, in: dialog, options: options)
        }
        let words = [sentPrompt, shownPrompt].map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }.sorted { $0.count < $1.count }
        return words[0].count >= 40 && words[1].hasSuffix(words[0])
    }

    /// The declared step a prompt asks: as `QuestionDialog.page` reads it, or the one step whose
    /// question ends with the prompt (the screen keeps a long question's last twelve lines).
    private static func step(of prompt: String, in dialog: QuestionDialog, options: [TerminalChoice])
        -> QuestionDialog.Page? {
        if let page = dialog.page(prompt: prompt, choices: options) {
            return page
        }
        let asked = QuestionDialog.comparable(prompt)
        guard asked.count >= 30 else { return nil }
        let ending = dialog.steps.indices
            .filter { QuestionDialog.comparable(dialog.steps[$0].question).hasSuffix(asked) }
        return ending.count == 1 ? .step(ending[0]) : nil
    }

    /// `samePage` against the page a terminal screen shows.
    static func samePage(_ sent: String, screen: String, dialog: QuestionDialog?) -> Bool {
        let card = card(on: screen)
        return !card.choices.isEmpty
            && samePage(sent, currentPrompt: card.prompt, options: card.choices, dialog: dialog)
    }
}

extension CockpitRootView {
    /// One question per terminal page and session: every question of a session takes the options its
    /// screen shows, and each became a card on the phone. The dialog itself is kept, else the first.
    static func oneCompanionQuestionPerDialog(_ questions: [CockpitQuestion]) -> [CockpitQuestion] {
        var kept: [String: Int] = [:]
        var result: [CockpitQuestion?] = []
        for question in questions {
            guard let key = dialogKey(question) else {
                result.append(question)
                continue
            }
            if let index = kept[key], let other = result[index] {
                if dialogRank(question) < dialogRank(other) {
                    result[index] = question
                }
            } else {
                kept[key] = result.count
                result.append(question)
            }
        }
        // A delegation or coordinator question beside the dialog's own card loses the options it took
        // from the screen: a press under it went into the terminal instead of answering its request.
        return result.compactMap { question in
            guard var question, dialogKey(question) == nil, let key = screenKey(question), kept[key] != nil
            else { return question }
            question.choices = []
            question.freeTextChoice = nil
            question.choicePrompt = nil
            question.choiceContext = ""
            return question
        }
    }

    /// A session's own question at the end of a turn (typed into its terminal) that a newer one of the
    /// same session took over. A tile shows one prompt at a time and each read gives a session at most
    /// one own question (`CockpitQuestionPlaces.merge`); older ones stay on the desk only as owed
    /// (`ClosedQuestionTracker.isOwed`), and the session asking again settles them. Delegation failure
    /// notices take the terminal route too but are requests of their own and all stay.
    static func newestTurnQuestionPerSession(_ questions: [CockpitQuestion]) -> [CockpitQuestion] {
        func isTurnQuestion(_ question: CockpitQuestion) -> Bool {
            question.route == .terminal && [.turnEnd, .codexInput].contains(question.source)
        }
        var newest: [SessionID: (index: Int, askedAt: Date)] = [:]
        for (index, question) in questions.enumerated() where isTurnQuestion(question) {
            let askedAt = question.askedAt ?? .distantPast
            if let kept = newest[question.sessionID], kept.askedAt >= askedAt {
                continue
            }
            newest[question.sessionID] = (index, askedAt)
        }
        return questions.enumerated().filter { index, question in
            !isTurnQuestion(question) || newest[question.sessionID]?.index == index
        }.map(\.element)
    }

    /// What the phone and WebCockpit see: only valid, open questions of active non-stopped sessions
    /// (not already answered, delivering or superseded in the inbox), one card per dialog and only a
    /// session's newest question at the end of a turn (TC#320).
    func companionQuestions(now: Date, shortIDs: [String: String]? = nil) -> [CompanionQuestion] {
        let sessions = Dictionary(workspaceSessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let restoring = questionCenter.closures.restoring(at: now)
        let open = questionCenter.desk.filter { question in
            guard !questionCenter.suppressesAttention(question, now),
                  !questionCenter.wasAnswered(question, now: now),
                  !questionCenter.isDelivering(question.id),
                  let session = sessions[question.sessionID],
                  !scopeStopped(session) else { return false }
            let runs = runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
            guard runs || restoring.contains(question.id) else { return false }
            if let occurrence = inboxQuestionOccurrence(question),
               let item = automation?.inboxProjection.item(for: occurrence),
               [.resolved, .superseded].contains(item.event.status) || item.disposition.suppressesAttention(at: now) {
                return false
            }
            return true
        }
        let shortIDs = shortIDs ?? Self.publishedShortIDsByEventID()
        let sessionQuestions = Self.oneCompanionQuestionPerDialog(Self.newestTurnQuestionPerSession(open))
            .map { asked -> CompanionQuestion in
                var mirrored = companionQuestion(asked, now: now)
                let inboxID = mirrored.inboxEventID
                    ?? inboxQuestionOccurrence(asked).map(CockpitInboxProjection.questionEventID)
                mirrored.shortID = Self.companionShortID(
                    inboxEventID: inboxID, questionID: asked.id, shortIDs: shortIDs,
                )
                return mirrored
            }
        let boardQuestions = CockpitBoardWaitingQuestions.questions(
            CockpitBoardOverviewSource.shared.entries, excludingStopped: stoppedBoardTargets(),
        ) {
            CockpitCompanion.shared.askedAt($0, now: now)
        }.map { board -> CompanionQuestion in
            var numbered = board
            numbered.shortID = shortIDs[board.questionID]
            return numbered
        }
        return sessionQuestions + boardQuestions
    }

    /// Short inbox numbers (`Q<n>`) keyed by `eventID` from the published `cockpit_inbox_decisions` list.
    static func publishedShortIDsByEventID(
        _ entries: [InboxDecisionEntry]? = CockpitInboxHygieneClock.lastPublished,
    ) -> [String: String] {
        Dictionary(
            (entries ?? []).compactMap { entry in
                entry.shortID.map { (entry.eventID, $0) }
            },
            uniquingKeysWith: { first, _ in first },
        )
    }

    /// Strictly binds a session question's `shortID` to its published `eventID` (inbox entry or tile dialog).
    static func companionShortID(
        inboxEventID: String?, questionID: String, shortIDs: [String: String],
    ) -> String? {
        let tile = CockpitInboxTileDialog.eventPrefix + CockpitInboxTileDialog.Kind.question.rawValue
            + "|" + questionID
        return inboxEventID.flatMap { shortIDs[$0] } ?? shortIDs[tile]
    }

    /// The question an iPhone answer names; when that ID is gone, the one screen selection of the same
    /// session whose page the answer's page key still names (`samePage`). Only a selection read from the
    /// screen, without a native occurrence, has no identity but its page: a question with one (a Claude
    /// dialog's tool use) keeps its ID, so a late answer never reaches another dialog with the same page.
    func companionAnsweredQuestion(_ command: CompanionCommand, page: String?) -> CockpitQuestion? {
        guard let questionID = command.questionID else { return nil }
        if let question = questionCenter.question(id: questionID) {
            if question.apiQuestionPageKey != nil || page?.hasPrefix("api:") == true {
                guard let expected = question.apiQuestionPageKey, page == expected else { return nil }
            }
            return question
        }
        guard let page, let session = command.sessionID
            ?? questionID.split(separator: "|").first.flatMap({ UUID(uuidString: String($0)) })
        else { return nil }
        let headline = questionID.split(separator: "|", maxSplits: 1).last?.components(separatedBy: "\n\n").first
        let matching = Self.oneCompanionQuestionPerDialog(questionCenter.all.filter {
            $0.sessionID.rawValue == session && $0.occurrenceID == nil && $0.route == .openOnly
                && $0.question.components(separatedBy: "\n\n").first == headline && Self.dialogKey($0) != nil
                && TerminalChoicePage.samePage(
                    page, currentPrompt: $0.choicePrompt, options: $0.choices, dialog: $0.dialog,
                )
        })
        return matching.count == 1 ? matching[0] : nil
    }

    private static func dialogKey(_ question: CockpitQuestion) -> String? {
        // Delegations and the coordinator's questions are requests of their own, whatever the screen shows.
        switch question.route {
        case .openOnly, .terminal, .goalWait: break
        case .codexAsync, .delegation, .orchestration: return nil
        }
        return screenKey(question)
    }

    private static func screenKey(_ question: CockpitQuestion) -> String? {
        if case .codexAsync = question.route {
            return nil
        }
        guard !question.choices.isEmpty else { return nil }
        let page = TerminalChoicePage.key(prompt: question.choicePrompt, options: question.choices)
        return question.sessionID.rawValue.uuidString + "\n" + page
    }

    private static func dialogRank(_ question: CockpitQuestion) -> Int {
        switch question.route {
        case .openOnly: question.dialog == nil ? 1 : 0
        case .terminal: 2
        default: 3
        }
    }
}
