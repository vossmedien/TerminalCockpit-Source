import AutomationDomain
import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

/// A dialog that waits in a tile without an inbox entry (a hook's permission or access request, a question read
/// from the terminal), listed by `cockpit_inbox_decisions` so nothing waits unseen. A permission or terminal
/// selection is confirmed in the tile only; a paused goal's question takes a choice through the goal wait's own
/// way (22.11.2026), a prose question its choice or free text through the inbox answer way (E2E 2001, TC#207).
struct CockpitInboxTileDialog: Equatable {
    enum Kind: String {
        case permission, question
    }

    /// Stable across passes: the hook's request ID or the question's ID.
    let key: String
    let kind: Kind
    let sessionID: SessionID
    let projectID: ProjectID?
    let title: String
    /// A paused goal's choices (`CockpitQuestion.answerOptions`); none: confirmed in the tile.
    var options: [String] = []
    /// What the question says, shown with its choices.
    var body: String?
    /// Claude's plan approval (ExitPlanMode): the dialog id `cockpit_session_answer` names; its options only there.
    var planDialogID: String?
    /// Several questions in one: no single click answers them, and the body shows them uncut.
    var asksSeveral = false
    /// Prose listing no options (several questions in one): free text answers it (`takesInboxText`, TC#207).
    var takesText = false

    static let eventPrefix = "tile-dialog|"

    var eventID: String {
        Self.eventPrefix + kind.rawValue + "|" + key
    }

    static let confirmInTile = String(
        localized: "In der Kachel bestätigen: Dieser Dialog wartet in der Kachel und lässt sich nur dort beantworten.",
        bundle: .main,
    )

    /// A shown question the Inbox holds no entry for (`inboxEventID` nil); one it holds, closed, archived or put
    /// off is the Inbox's (TC#138): listed here as well, it stood twice and stayed after the answer.
    static func question(
        _ question: CockpitQuestion, session: String, projectID: ProjectID?, inboxEventID: String?,
    ) -> Self? {
        guard inboxEventID == nil else { return nil }
        let several = question.asksSeveralOpenSteps || question.asksSeveralInProse || question.dialogPageUnknown
        let whole = question.asksSeveralOpenSteps ? question.openStepsSummary : question.completeText
        return .init(
            key: question.id, kind: .question, sessionID: question.sessionID, projectID: projectID,
            title: "\(session): \(question.presentedText.ask)",
            options: question.takesInboxChoice ? question.answerOptions : [],
            body: several ? whole : String(question.completeText.prefix(1500)),
            asksSeveral: several, takesText: question.takesInboxText,
        )
    }

    /// Whether the text asks more than one question: two "?" ending a sentence outside code, block quotes and
    /// links, wherever they stand (one line, a list, quotation marks). With a marked decision only the text
    /// from there on counts: a question in the report before it is none to answer. In doubt it is several.
    static func asksSeveral(_ text: String) -> Bool {
        let prose = text.replacingOccurrences(of: #"(?s)```.*?```"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"`[^`\n]*`"#, with: "", options: .regularExpression)
        let written = prose.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix(">") }
        let decision = written.firstIndex {
            ReplyMarker.find(in: String($0)).map { $0.marker == .decision && !$0.isInferred } ?? false
        }
        let lines = written[(decision ?? written.startIndex)...]
        let marks = { (line: Substring) in
            line.ranges(of: /\?(?=[\s*_)"'“”„»«’]|$)/).count
        }
        return lines.map(marks).reduce(0, +) >= 2
    }

    /// The entry a lead's note names (`queueLeadAnswerNote`) for a question the Inbox holds none for.
    static func noteItem(_ request: InboxActionRequest, question: CockpitQuestion) -> InboxItem {
        InboxItem(
            event: InboxEvent(
                id: request.eventID, kind: .question, status: .waiting, title: question.project,
                body: question.completeText, source: .init(label: question.project, sessionID: question.sessionID),
            ),
            disposition: .init(eventID: request.eventID),
        )
    }

    /// One entry per waiting tile the listed decisions do not show, the permission first; `firstSeen` keeps its date
    /// stable. An archived entry stays off while its dialog waits; a question YOLO holds covers nothing (Pling).
    static func entries(
        _ dialogs: [Self], listed: [InboxDecisionEntry], firstSeen: [String: Date], archived: Set<String> = [],
    ) -> [InboxDecisionEntry] {
        var covered = Set(listed.filter { $0.status == "waiting" && $0.yoloHeld != true }.compactMap(\.sessionID))
        let ordered = dialogs.filter { $0.kind == .permission } + dialogs.filter { $0.kind == .question }
        return ordered.compactMap { dialog in
            let session = dialog.sessionID.rawValue.uuidString.lowercased()
            guard !archived.contains(dialog.eventID), covered.insert(session).inserted else { return nil }
            let plan = dialog.options.isEmpty ? nil : dialog.planDialogID
            let answerable = dialog.kind == .question && (!dialog.options.isEmpty || dialog.takesText) && plan == nil
            let body = plan.map { planBody(dialog, dialogID: $0) } ?? (answerable ? dialog.body ?? dialog.title : nil)
                ?? (dialog.asksSeveral ? dialog.body.map { $0 + "\n\n" + confirmInTile } : nil)
            return InboxDecisionEntry(
                eventID: dialog.eventID, kind: dialog.kind.rawValue, status: "waiting", title: dialog.title,
                body: body ?? confirmInTile, sessionID: session,
                projectID: dialog.projectID?.rawValue.uuidString.lowercased(), eventRevision: 0, groupedCount: nil,
                updatedAt: firstSeen[dialog.eventID] ?? .distantPast, answerable: answerable,
                options: (answerable || plan != nil) && !dialog.options.isEmpty ? dialog.options : nil,
            )
        }
    }

    /// The plan dialog's text with the way its options are chosen: by number, with this dialog id.
    private static func planBody(_ dialog: Self, dialogID: String) -> String {
        let way = String(
            localized: """
            Planfreigabe: Eine Option wählt nur ein erlaubter externer Agent mit cockpit_session_answer \
            (option = Nummer, dialog = \(dialogID)); sonst in der Kachel bestätigen.
            """,
            bundle: .main,
        )
        return (dialog.body ?? dialog.title) + "\n\n" + way
    }

    /// `cockpit_inbox_action` archive of a listed tile entry: nil when archived, otherwise why not; callers as for an
    /// inbox entry (`inboxCallerMayAct`). An open permission stays listed until the tile answers it.
    static func archive(
        _ request: InboxActionRequest, listed: [InboxDecisionEntry]?, externalAllowed: Bool,
        archived: inout Set<String>,
    ) -> String? {
        guard request.action == .archive else { return confirmInTile }
        guard let entry = listed?.first(where: { $0.eventID == request.eventID }) else {
            return "Mitteilung nicht gefunden."
        }
        guard entry.kind == Kind.question.rawValue else {
            return "Ein offener Berechtigungsdialog bleibt sichtbar, bis er in der Kachel beantwortet ist."
        }
        guard callerMayAct(request.caller, session: entry.sessionID, externalAllowed: externalAllowed) else {
            return "Keine Berechtigung für diese Mitteilung."
        }
        archived.insert(entry.eventID)
        return nil
    }

    /// The callers of an inbox entry (`inboxCallerMayAct`): an allowed external agent, or the session itself.
    static func callerMayAct(_ caller: String, session: String?, externalAllowed: Bool) -> Bool {
        guard !caller.hasPrefix("external:") else { return externalAllowed }
        return caller.hasPrefix("session:") && session != nil
            && caller.dropFirst("session:".count).lowercased() == session
    }

    /// The question key of a listed tile question's event ID; nil for a permission or another entry.
    static func questionKey(_ eventID: String) -> String? {
        let prefix = eventPrefix + Kind.question.rawValue + "|"
        return eventID.hasPrefix(prefix) ? String(eventID.dropFirst(prefix.count)) : nil
    }

    /// A tile question's session (its key starts with it): its answers take turns (`CockpitInboxAnswerQueue`).
    static func answerSessionKey(_ eventID: String) -> String? {
        questionKey(eventID)?.split(separator: "|").first.map(String.init)
    }

    /// Who may choose for a tile question from the inbox: an allowed external agent, never the waiting session
    /// itself; its goal was paused because it waits for the user (review 22.11.2026).
    static func mayAnswerGoalWait(_ caller: String, externalAllowed: Bool) -> Bool {
        caller.hasPrefix("external:") && externalAllowed
    }
}

extension CockpitRootView {
    /// The question an inbox answer to a tile entry goes to: a paused goal's, a prose question (its option, or free
    /// text where it lists none, TC#207) or a bound lead's (TC#329), still shown and unanswered, by an allowed caller;
    /// nil leaves it to the tile (`confirmInTile`), as a selection on screen does: typed words would land there.
    func tileDialogQuestion(for request: InboxActionRequest) -> CockpitQuestion? {
        let text = request.text ?? ""
        guard let key = CockpitInboxTileDialog.questionKey(request.eventID),
              let question = questionCenter.shownOrSnoozed.first(where: { $0.id == key }),
              takesTileAnswer(question, text: text), !questionCenter.wasAnswered(question),
              // Not the same words asked anew or answered since; nothing typed unconfirmed (review 6b0d309c8).
              question.route == .goalWait
              || !question.askedAgain(after: request.createdAt, userTurnAt(question.sessionID)),
              !answerLocked(question), // The lock every answer way keeps to (TC#220).
              CockpitInboxTileDialog.mayAnswerGoalWait(
                  request.caller, externalAllowed: ExternalAgentControlSetting.isOn,
              )
        else { return nil }
        return question
    }

    /// A tile showing Claude's plan approval (`PermissionDialog.isPlanApproval`, hook or screen) lists its numbered
    /// options and the dialog id `cockpit_session_answer` takes; any other dialog stays the tile's (42b7b9180).
    func withPlanApproval(_ dialog: CockpitInboxTileDialog, session: WorkspaceSession?) -> CockpitInboxTileDialog {
        guard let session, let card = liveChoiceCard(session),
              PermissionDialog.isPlanApproval(prompt: card.prompt, choices: card.choices),
              let token = openDialogToken(session.id)
        else {
            if let lead = leadTileDialog(dialog) {
                return lead
            }
            // Prose beside a selection on screen: no options, no free text; typed words would land there.
            guard dialog.kind == .question, !dialog.options.isEmpty || dialog.takesText, let session,
                  openDialogSummary(session.id) != nil else { return dialog }
            var held = dialog
            (held.options, held.takesText) = ([], false)
            return held
        }
        var plan = dialog
        plan.options = card.choices.map { "\($0.number). \($0.label)" }
        plan.planDialogID = token
        plan.body = dialog.body ?? card.prompt
        return plan
    }
}

extension CockpitQuestion {
    /// A tile question the inbox answer way takes: a paused goal's, or prose from a turn's end with no selection,
    /// dialog or free-text row; a Codex input only with its native occurrence, else its words may be the last one's.
    var takesInboxChoice: Bool {
        route == .goalWait || (
            route == .terminal && choices.isEmpty && dialog == nil && freeTextChoice == nil
                && (source == .turnEnd || source == .codexInput && occurrenceID?.isEmpty == false)
        )
    }

    var takesInboxText: Bool {
        route == .terminal && takesInboxChoice && (answerOptions.isEmpty
            || (!showsSuggestedChoices && QuestionTextChoices.choices(in: completeText).isEmpty
                && !QuestionTextChoices.asksYesOrNo(completeText)))
    }

    /// Prose that asks several questions; a native question item is one question by its identity.
    var asksSeveralInProse: Bool {
        switch route {
        case .terminal: takesInboxChoice && CockpitInboxTileDialog.asksSeveral(completeText)
        case .orchestration: CockpitInboxTileDialog.asksSeveral(completeText)
        // The wait's own actions steer the goal and answer no question of its text; suggested answers do.
        case .goalWait: !suggestedOptions.isEmpty && CockpitInboxTileDialog.asksSeveral(completeText)
        case .codexAsync, .openOnly, .delegation: false
        }
    }

    /// A declared dialog with more than one step still open: answered whole (`wholeDialogAnswers`).
    var asksSeveralOpenSteps: Bool {
        guard let start = wholeDialogStart, let dialog else { return false }
        return dialog.steps.count - start > 1
    }

    /// The entry's body where several questions wait: all of them in full, and for a dialog how to answer.
    var severalQuestionsBody: String? {
        if let open = openStepsSummary {
            return open + "\n\n" + Self.wholeAnswerHint
        }
        return asksSeveralInProse ? completeText : nil
    }

    /// The steps still open, numbered as the whole answer's lines are.
    var openStepsSummary: String? {
        guard asksSeveralOpenSteps, let start = wholeDialogStart, let dialog else { return nil }
        return QuestionDialog(steps: Array(dialog.steps[start...])).summary
    }

    private static let wholeAnswerHint = """
    Antwort: eine Zeile je offene Frage, in dieser Reihenfolge (Nummer oder Text der Option). \
    Eine unvollständige Antwort wird abgelehnt, es wird nichts teilweise zugestellt.
    """

    /// The declared option a label on screen stands for, uncut: the one it equals, else the one it starts.
    func declaredLabel(of choice: TerminalChoice) -> String? {
        guard let dialog, case let .step(index)? = dialogPage else { return nil }
        let shown = QuestionDialog.comparable(choice.plainLabel)
        let labels = dialog.steps[index].options.map(\.label)
        let exact = labels.filter { QuestionDialog.comparable($0) == shown }
        guard exact.isEmpty else { return exact.count == 1 ? exact[0] : nil }
        guard shown.count >= 8 else { return nil }
        let started = labels.filter { QuestionDialog.comparable($0).hasPrefix(shown) }
        return started.count == 1 ? started[0] : nil
    }

    /// The reply as the screen's selection takes it: a label becomes the number of the one option on screen
    /// that stands for it, so no wording decides the press; a number stays that option. Nil where none or
    /// several do, or two rows read alike: nothing is pressed or typed then. Any other reply stays as it is.
    func inboxDialogReply(_ text: String) -> String? {
        guard route == .openOnly, !choices.isEmpty, !asksSeveralOpenSteps else { return text }
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let same = { (label: String) in
            label.compare(reply, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        let rows = choices.filter { !$0.isMetaOption && $0 != freeTextChoice }
        if rows.contains(where: { String($0.number) == reply }) {
            return text
        }
        let alike = rows.filter { same($0.plainLabel) }
        guard alike.count < 2 else { return nil }
        guard let dialog, case let .step(index)? = dialogPage,
              dialog.steps[index].options.contains(where: { same($0.label) })
        else { return alike.first.map { String($0.number) } ?? text }
        let hits = rows.filter { declaredLabel(of: $0).map(same) == true }
        return hits.count == 1 ? String(hits[0].number) : nil
    }
}
