import CoreDomain
import Foundation

/// A supervised session's situation as the prefilter sees it before a coordinator round.
public struct OrchestrationTriageInput: Sendable {
    public let taskID: OrchestrationTaskID
    public let sessionID: SessionID
    public let goal: String
    public let status: String
    public let recentMessages: [String]
    public let nativeState: OrchestrationTriageNativeState?

    public init(
        taskID: OrchestrationTaskID,
        sessionID: SessionID,
        goal: String,
        status: String,
        recentMessages: [String],
        nativeState: OrchestrationTriageNativeState? = nil,
    ) {
        self.taskID = taskID
        self.sessionID = sessionID
        self.goal = goal
        self.status = status
        self.recentMessages = recentMessages
        self.nativeState = nativeState
    }
}

/// The prefilter's verdict for one session. `skips` is only true when the site is live and the verdict is
/// confident; in shadow it is always false.
public struct OrchestrationTriageVerdict: Sendable {
    public let state: String
    public let confidence: Double
    public let skips: Bool
    public let operationID: UUID?
    public let sourceRevision: String?

    public init(
        state: String, confidence: Double, skips: Bool,
        operationID: UUID? = nil, sourceRevision: String? = nil,
    ) {
        self.state = state
        self.confidence = confidence
        self.skips = skips
        self.operationID = operationID
        self.sourceRevision = sourceRevision
    }
}

/// The app's first decision instance before a coordinator round; the feature never calls the model itself.
@MainActor
public protocol OrchestrationSessionTriaging: AnyObject {
    func triage(_ inputs: [OrchestrationTriageInput]) async -> [OrchestrationTaskID: OrchestrationTriageVerdict]
    /// What the coordinator made of each assessed session, in the triage's state vocabulary.
    func settle(_ outcomes: [OrchestrationTaskID: String])
    /// A round in which every session was skipped.
    func noteSkippedRound(_ verdicts: [OrchestrationTaskID: OrchestrationTriageVerdict])
    /// Post-filter receipt; proposed skips rejected by controller guards remain unexecuted.
    func noteFilteredSessions(
        _ skipped: [OrchestrationTaskID: OrchestrationTriageVerdict], roundSkipped: Bool,
    )
}

public extension OrchestrationSessionTriaging {
    /// Legacy implementations only receive their existing all-skipped callback.
    func noteFilteredSessions(
        _ skipped: [OrchestrationTaskID: OrchestrationTriageVerdict], roundSkipped: Bool,
    ) {
        if roundSkipped {
            noteSkippedRound(skipped)
        }
    }
}

extension OrchestrationController {
    /// Drops sessions the triage confidently judged as not needing the coordinator. Without a triage, on
    /// failure or in shadow every session stays.
    func prefilter(
        _ changed: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
    ) async -> [OrchestrationTaskID: OrchestrationRuntimeSnapshot] {
        await reconcileIndependentWork(generation: generation)
        guard let triage, !changed.isEmpty else { return changed }
        let expectedGeneration = generation
        let owners = state.tasks.filter { changed[$0.id] != nil }
        let inputs = changed.map { id, snapshot in
            OrchestrationTriageInput(
                taskID: id, sessionID: snapshot.identity.sessionID,
                goal: snapshot.goal ?? state.tasks.first { $0.id == id }?.source.goal ?? "",
                status: [snapshot.status, snapshot.goalStatus].compactMap(\.self).joined(separator: ", "),
                recentMessages: Array(snapshot.recentMessages.suffix(3)),
                nativeState: OrchestrationTriageNativeState(snapshot),
            )
        }
        let verdicts = await triage.triage(inputs)
        guard mayApplyTriage(owners, changed: changed, generation: expectedGeneration)
        else { return changed }
        let kept = changed.filter { id, snapshot in
            if needsIndependentWorkReview(id, snapshot: snapshot) {
                return true
            }
            guard let verdict = verdicts[id], verdict.skips else { return true }
            if let snapshot = changed[id], OrchestrationTriageNativeState(snapshot).requiresAssessment {
                return true
            }
            if let revision = verdict.sourceRevision, revision != changed[id]?.revision {
                return true
            }
            return !mayTriageSkip(id, verdict: verdict)
        }
        let skipped = verdicts.filter { changed[$0.key] != nil && kept[$0.key] == nil }
        triage.noteFilteredSessions(skipped, roundSkipped: kept.isEmpty)
        if kept.count < changed.count {
            let skipped = changed.count - kept.count
            OrchestrationLog.logger
                .notice("prefilter skipped \(skipped, privacy: .public) of \(changed.count, privacy: .public)")
        }
        return kept
    }

    /// Only the coordinator clears a decision it recorded: confident "working" verdicts kept an answered
    /// decision for hours (CaeliCrawler, 30.09.2026). A session with a decision on record is skipped
    /// only while the triage, too, says it needs the user; an answered one is always judged again.
    private func mayTriageSkip(_ id: OrchestrationTaskID, verdict: OrchestrationTriageVerdict) -> Bool {
        guard let snapshot = state.tasks.first(where: { $0.id == id })?.snapshot,
              snapshot.recordsUserDecision
        else { return true }
        return !snapshot.awaitsDecisionReview && verdict.state == DecisionCatalog.SessionState.needsUser.rawValue
    }

    /// A supervised session's question goes to the coordinator at once instead of waiting for the regular
    /// spacing; at most one such round per `urgentAssessmentSpacing`. False when the coordinator cannot
    /// take it now (a round runs, or one ran within the spacing): the task stays queued and a later call
    /// tries again. True once the round ran, or when there is nothing to assess.
    @discardableResult
    public func assessQuestionNow(sessionID: SessionID) async -> Bool {
        guard state.settings.enabled, !isPaused,
              let task = state.tasks.first(where: { !$0.isArchived && $0.responsibleSession?.sessionID == sessionID })
        else { return true }
        enqueue(task.id)
        guard pending.contains(task.id) else { return true }
        guard !isEvaluating,
              Date().timeIntervalSince(lastCheckedAt ?? .distantPast) >= Self.urgentAssessmentSpacing
        else { return false }
        evaluationTask?.cancel()
        evaluationTask = nil
        evaluationID = nil
        await evaluatePending()
        scheduleEvaluation()
        return true
    }

    /// Compare with the coordinator's current result for each assessed session. A session it left
    /// without a finding while it asks is waiting for the user; an idle one without a finding says
    /// nothing (working or done) and stays open. Only 23 % of the verdicts had an outcome (26.–29.09.).
    /// This is an action proxy, not independently observed session state.
    func settleTriage(
        _ findings: [OrchestrationFinding], assessed: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
        revisions: [OrchestrationTaskID: Int],
    ) {
        guard let triage else { return }
        var outcomes: [OrchestrationTaskID: String] = [:]
        // A session that changed during the round got no current finding; its verdict stays open.
        let current = assessed.filter { id, _ in
            revisions[id] == state.tasks.first { $0.id == id && !$0.isArchived }?.snapshot.revision
        }
        for (id, snapshot) in current {
            if let finding = findings.first(where: { $0.taskID == id.rawValue }) {
                outcomes[id] = Self.triageOutcome(finding, settings: state.settings)
            } else {
                outcomes[id] = Self.silentOutcome(snapshot)
            }
        }
        triage.settle(outcomes)
    }

    static func silentOutcome(_ snapshot: OrchestrationRuntimeSnapshot) -> String? {
        let hasUserQuestion = snapshot.questionOccurrenceID != nil
            || snapshot.status.localizedCaseInsensitiveContains("waiting")
        return hasUserQuestion ? DecisionCatalog.SessionState.needsUser.rawValue : nil
    }

    static func triageOutcome(_ finding: OrchestrationFinding?, settings: OrchestrationSettings) -> String? {
        typealias State = DecisionCatalog.SessionState
        guard let finding, !finding.reason.isEmpty, finding.reason.count <= 4000, finding.summary.count <= 4000
        else { return nil }
        if finding.isProtectedAnswer {
            return State.needsUser.rawValue
        }
        if finding.answersQuestion == true {
            return State.orchestratorCanAnswer.rawValue
        }
        if finding.permittedUserQuestion(in: settings) != nil {
            return State.needsUser.rawValue
        }
        if finding.wrapUp == true {
            return State.done.rawValue
        }
        let proposal = finding.proposal?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return proposal.isEmpty && finding.delegation == nil ? State.working.rawValue : State.stuck.rawValue
    }
}
