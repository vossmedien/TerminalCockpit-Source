import CoreDomain
import Foundation

/// How an assessment updates a recorded user decision. The coordinator judges it again against the
/// newest messages; the merge dates the decision by where its quotes stand in the conversation it
/// judged, so a judgement that merely repeats an answered question does not make it ask again.
extension OrchestrationController {
    /// Writes the finding's judgement of the task, as of the session state it judged: a user turn
    /// after that read answers what it found.
    func recordJudgement(
        _ finding: OrchestrationFinding, previous: OrchestrationTaskSnapshot,
        judged: OrchestrationRuntimeSnapshot?, at index: Int,
    ) {
        let judgedAt = judged?.capturedAt ?? Date()
        let status = completionStatus(finding.status, for: state.tasks[index].id)
        state.tasks[index].snapshot.status = status
        state.tasks[index].snapshot.currentStep = status != finding.status
            ? completionBlocker(for: state.tasks[index].id) : finding.summary
        state.tasks[index].snapshot.decisionRaisedAt = Self.decisionRaisedAt(
            previous: previous, status: status, evidence: finding.evidence, judged: judged, judgedAt: judgedAt,
        )
        state.tasks[index].snapshot.assessedAt = judgedAt
        state.tasks[index].snapshot.assessedRevision = state.tasks[index].snapshot.revision
    }

    /// When the decision a finding judges was raised. Without a turn of the user's own since the
    /// recorded decision, it is the same open decision and keeps its time. After such a turn, the
    /// finding's quotes decide: one from the user's turn or later rests on the session's newest
    /// state (a question asked again or anew, or the user's message that leaves it open), raised
    /// with this judgement; quotes only from before it carry the answered question over. Quotes the
    /// judged messages do not hold count as the earlier question when they repeat its evidence.
    static func decisionRaisedAt(
        previous: OrchestrationTaskSnapshot, status: OrchestrationTaskStatus, evidence: [String],
        judged: OrchestrationRuntimeSnapshot?, judgedAt: Date,
    ) -> Date? {
        guard status == .decisionRequired else { return nil }
        let carried = previous.status == .decisionRequired ? previous.decisionStatusRaisedAt : nil
        let turn = [previous.lastUserTurnAt, judged?.lastUserTurnAt].compactMap(\.self).max()
        guard let turn, turn > carried ?? .distantPast else { return carried ?? judgedAt }
        // A turn older than every message read leaves them all after it.
        let boundary = judged?.lastUserTurnAt == nil ? 0 : judged?.messagesBeforeUserTurn ?? 0
        let positions = evidence.compactMap { OrchestrationQuote.position(of: $0, in: judged?.recentMessages ?? []) }
        if positions.contains(where: { $0 >= boundary }) {
            return judgedAt
        }
        if !positions.isEmpty {
            return carried ?? turn.addingTimeInterval(-1)
        }
        let earlier = previous.evidence.compactMap(\.summary)
        return carried.flatMap { OrchestrationQuote.repeats(evidence, earlier) ? $0 : nil } ?? judgedAt
    }

    /// Keeps the newest user turn the runtime reported; a read part without one does not forget it.
    /// True when the task holds a decision answered since its last judgement.
    func noteUserTurn(of fresh: OrchestrationRuntimeSnapshot, at index: Int) -> Bool {
        let turns = [state.tasks[index].snapshot.lastUserTurnAt, fresh.lastUserTurnAt].compactMap(\.self)
        state.tasks[index].snapshot.lastUserTurnAt = turns.max()
        return state.tasks[index].snapshot.awaitsDecisionReview
    }

    /// An assessed task the coordinator left without a finding keeps its last judgement, except a
    /// decision the user has answered in the session since: nothing confirmed it again, so it goes
    /// until the next judgement instead of asking for hours on an old status and step.
    func settleOmittedDecisions(
        _ findings: [OrchestrationFinding], assessed: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
        revisions: [OrchestrationTaskID: Int],
    ) {
        let judged = Set(findings.map(\.taskID))
        for (id, snapshot) in assessed where !judged.contains(id.rawValue) {
            guard let index = state.tasks.firstIndex(where: { $0.id == id && !$0.isArchived }),
                  revisions[id] == state.tasks[index].snapshot.revision,
                  state.tasks[index].snapshot.hasAnsweredDecision()
            else { continue }
            if state.tasks[index].snapshot.status == .decisionRequired {
                state.tasks[index].snapshot.status = .unknown
                state.tasks[index].snapshot.currentStep = nil
                state.tasks[index].snapshot.evidence = []
                state.tasks[index].snapshot.decisionRaisedAt = nil
            }
            if state.tasks[index].snapshot.blocker?.kind == .userDecision {
                state.tasks[index].snapshot.blocker = nil
            }
            state.tasks[index].snapshot.assessedAt = snapshot.capturedAt
            OrchestrationLog.logger.notice("answered decision dropped: the coordinator did not judge it again")
        }
    }
}

/// Where a coordinator's quote stands in the messages it judged.
enum OrchestrationQuote {
    /// The newest message holding the quote, ignoring the speaker, quotation marks, emphasis, case
    /// and spacing; a quote shortened with "…" needs each longer piece. Nil when none holds it.
    static func position(of quote: String, in messages: [String]) -> Int? {
        let pieces = passage(quote).components(separatedBy: "…").flatMap { $0.components(separatedBy: "...") }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count >= 12 }
        guard !pieces.isEmpty else { return nil }
        return messages.lastIndex { message in
            let text = normalized(message)
            return pieces.allSatisfy(text.contains)
        }
    }

    /// One quote names the same passage as an earlier one: either contains the other.
    static func repeats(_ quotes: [String], _ earlier: [String]) -> Bool {
        let before = earlier.map(passage).filter { $0.count >= 16 }
        return quotes.map(passage).contains { quote in
            quote.count >= 16 && before.contains { $0.contains(quote) || quote.contains($0) }
        }
    }

    private static func passage(_ quote: String) -> String {
        normalized(quote.replacingOccurrences(of: #"^\s*[\p{L} ]{1,24}:\s*"#, with: "", options: .regularExpression))
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: #"["„“”'‚‘’«»*]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

public extension OrchestrationController {
    /// Whether the coordinator judges the task again: only then does a turn of the user's own stand
    /// for the answer to a decision it recorded, since only a judgement notices a new decision the
    /// session raises after that turn. A task outside the supervision, or with the coordinator
    /// switched off, keeps its recorded decision as it is. A pause counts as judged again: resuming
    /// assesses every selected task, and the app starts paused until it resumes.
    func judgesAgain(_ task: OrchestrationTask) -> Bool {
        state.settings.enabled && !task.isArchived
            && task.responsibleSession.map { state.settings.selectedSessions.contains($0) } == true
    }

    /// The task's status as far as it still holds (`OrchestrationTaskSnapshot.currentStatus`), with
    /// `userTurnAt` a fresher reading of the user's last own turn than the stored one.
    func currentStatus(of task: OrchestrationTask, userTurnAt: Date? = nil) -> OrchestrationTaskStatus {
        let status = judgesAgain(task) ? task.snapshot.currentStatus(userTurnAt: userTurnAt) : task.snapshot.status
        return completionStatus(status, for: task.id)
    }
}

extension OrchestrationController {
    func invalidatePendingDecisions() {
        for index in state.journal.indices {
            let decision = state.journal[index]
            guard [.proposed, .preparingDelivery].contains(decision.deliveryState) else { continue }
            if !state.settings.enabled || !state.settings.selectedSessions.contains(decision.target)
                || decision.policyRevision != state.settings.policy.version {
                state.journal[index].deliveryState = .cancelled
                state.journal[index].updatedAt = Date()
                // Its dropped proposal is this task's event; a newer policy version alone is none (TC#155).
                dependencyRefreshes.insert(decision.taskID)
                enqueue(decision.taskID)
            }
        }
    }
}
