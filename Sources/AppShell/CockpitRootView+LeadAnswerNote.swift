import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import Foundation

/// A project lead asks in prose: it runs in `dontAsk` mode (ADR 0037), so no dialog takes the answer.
/// Typed into its tile, the answer stayed "eingetippt, nicht abgeschickt" or "nicht zugestellt" (TC#147,
/// 22.11.2026). It goes through the lead binding's durable input journal instead, the user's words as
/// the user's, and the Inbox shows it delivered only once the session accepted it natively.
extension CockpitRootView {
    /// The lead binding of a session whose open question its journal answers (`noteLead`).
    func leadBindingTakingNote(_ question: CockpitQuestion) -> ProjectLeadBinding? {
        guard let binding = Self.noteLead(for: question, among: orchestration?.state.settings.projectLeads ?? [])
        else { return nil }
        return orchestration?.projectLead(for: binding.projectID) == binding ? binding : nil
    }

    /// A bound lead takes the user's answer to its question through its journal, also where the tile read
    /// the question's options as a selection, a dialog or a free-text row (TC#329, Q297: typed, it stood
    /// "nicht bestätigt" and came back into the reply field). Only a blocking dialog in the terminal (a
    /// permission prompt, `.openOnly`) keeps its own way, as do the other routes.
    nonisolated static func noteLead(
        for question: CockpitQuestion, among leads: [ProjectLeadBinding],
    ) -> ProjectLeadBinding? {
        guard question.route == .terminal else { return nil }
        return leads.first { $0.sessionID == question.sessionID }
    }

    /// The user's own answer from the card, a banner or the iPhone. True once the journal holds it: it
    /// is the answer then and is never typed beside it. Its Inbox receipt follows it durably, across a
    /// restart, until the lead accepted it ("Antwort zugestellt") or the journal says otherwise.
    func answerLeadQuestion(_ question: CockpitQuestion, text: String, binding: ProjectLeadBinding) async -> Bool {
        let requestID = UUID()
        let outcome = await sendProjectLeadMessage(text, binding: binding, requestID: requestID)
        let intent = requestID.uuidString
        let request = try? InboxActionRequest(
            id: intent,
            eventID: inboxQuestionOccurrence(question).map(CockpitInboxProjection.questionEventID) ?? question.id,
            action: .answer, text: text, eventRevision: 0, caller: "user",
        )
        // Only an answer the journal holds is given; anything else stays the user's to send again.
        let failure: String? = if case let .failed(detail) = outcome {
            detail
        } else if case let .failed(reason) = await Self.inboxAnswerNoteState(intent) {
            reason
        } else {
            nil
        }
        if let failure {
            if let request {
                await announceInboxAnswer(request, .failed(failure))
            }
            return false
        }
        CockpitLeadAnswerJournal.record(text, for: question)
        if let request {
            await followLeadAnswer(request, intent: intent)
        }
        return true
    }

    private func followLeadAnswer(_ request: InboxActionRequest, intent: String) async {
        let desk = InboxDecisionDesk(inbox: .standard)
        let delivery = InboxAnswerDelivery(
            state: .note, since: Date(), attempts: 1, nextAttemptAt: Date(), reason: Self.leadAnswerWaitingText,
            noteIntentID: intent,
        )
        let written = await Task.detached(priority: .utility) {
            CockpitInboxAnswerQueue.write { try desk.followNote(request, delivery: delivery) }
        }.value
        await announceInboxAnswer(request, written.map { .unconfirmed($0) } ?? .waiting(Self.leadAnswerWaitingText))
    }

    /// A lead's open prose question takes the Inbox answer as a note. While the card's own answer is under
    /// way it waits; while the note is queued the card takes none, and once queued the question is answered.
    func queueLeadAnswerNote(
        _ request: InboxActionRequest, item: InboxItem, session: WorkspaceSession, question: CockpitQuestion,
    ) async -> InboxAnswerAttempt {
        guard !questionCenter.wasAnswered(question) else { return .questionClosed }
        guard CockpitQuestionInFlight.ids.insert(question.id).inserted else {
            return .notReady(CockpitQuestionDelivery.inFlightText)
        }
        defer { CockpitQuestionInFlight.ids.remove(question.id) }
        let attempt = await queueInboxAnswerNote(request, item: item, session: session, open: true)
        guard case let .noteQueued(intent, _) = attempt else { return attempt }
        questionCenter.resolve(question)
        return .noteQueued(intentID: intent, questionOpen: true)
    }

    /// What `tileDialogQuestion` asks of the question itself: a paused goal's choice, or a prose question's option
    /// or free text with no selection open; a bound lead's answer of any words, which its journal takes (TC#329).
    func takesTileAnswer(_ question: CockpitQuestion, text: String) -> Bool {
        let typed = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if question.route != .goalWait, leadBindingTakingNote(question) != nil {
            return typed
        }
        guard question.takesInboxChoice, !question.answerOptions.isEmpty || question.takesInboxText else {
            return false
        }
        return question.route == .goalWait || openDialogSummary(question.sessionID) == nil
            // The key is the question's preview: a late answer must still be an option of what is open now.
            && (question.answerOptions.contains(text) || question.takesInboxText && typed)
    }

    /// A bound lead's question in `cockpit_inbox_decisions` is answerable through its journal (TC#329, Q297 stood
    /// `answerable: false`); nil for any other entry, which keeps its way (`withPlanApproval`).
    func leadTileDialog(_ dialog: CockpitInboxTileDialog) -> CockpitInboxTileDialog? {
        guard dialog.kind == .question,
              let question = questionCenter.shownOrSnoozed.first(where: { $0.id == dialog.key }),
              question.route != .goalWait, leadBindingTakingNote(question) != nil else { return nil }
        return dialog.answeredThroughJournal(question)
    }

    static let leadAnswerWaitingText = String(
        localized: "Die Antwort liegt im Eingabejournal des Leads und geht hinein, sobald er sie annimmt.",
        bundle: .main,
    )
}

extension CockpitInboxTileDialog {
    /// A bound lead's question as its journal answers it: the options its words list, or free text where they
    /// list none or ask several; a selection the tile read beside it no longer keeps it in the tile (TC#329).
    func answeredThroughJournal(_ question: CockpitQuestion) -> Self {
        var lead = self
        lead.asksSeveral = Self.asksSeveral(question.completeText)
        lead.options = lead.asksSeveral ? [] : question.answerOptions
        lead.takesText = lead.options.isEmpty
        lead.body = lead.asksSeveral ? question.completeText : String(question.completeText.prefix(1500))
        return lead
    }
}

/// The answers a lead's journal took (`answerLeadQuestion`): delivered, so a card never offers them again as
/// unsent (TC#329). By question and words; words the journal did not take still come back.
@MainActor
enum CockpitLeadAnswerJournal {
    private static var taken: [String: Set<String>] = [:]
    private static let limit = 64

    static func record(_ text: String, for question: CockpitQuestion) {
        if taken[question.id] == nil, taken.count >= limit {
            taken.removeAll()
        }
        taken[question.id, default: []].insert(normalized(text))
    }

    static func took(_ text: String, for question: CockpitQuestion) -> Bool {
        taken[question.id]?.contains(normalized(text)) ?? false
    }

    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
