import CoreDomain
import Foundation

/// The one new session start a candidate-bound one-shot assessment proposes. Delegations with
/// provider "auto" ended as "no unique new session start" without any trace of what the assessor
/// answered (5c4a3fa4, 0c73f30a, 13.10.). Its shape is logged now, without task text; an unusable
/// answer gets one correction round that names what was wrong, and a second miss starts the first
/// candidate of the existing assessor routing rule (`automaticSessionAssessmentCandidate`).
public struct BoundSessionStart: Sendable {
    /// The assessor's reasoning, or the fallback's own explanation.
    public let text: String
    /// The proposed action with its own task and contract; the fallback's carries the request task.
    public let proposal: OrchestratorAction
    /// The admitted provider, account, model and reasoning.
    public let bound: OrchestratorAction
}

public extension OrchestrationController {
    func boundSessionStart(
        _ selection: NewSessionTaskRequest, busyWait: Duration = .seconds(600), turnLimit: Duration? = nil,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> BoundSessionStart {
        var prompt = selection.prompt
        var firstFailure: NewSessionTaskRequest.Failure?
        for attempt in 1 ... 2 {
            let assessment = try await assessCandidateBoundSessionStart(
                prompt, candidates: selection.candidates, busyWait: busyWait, turnLimit: turnLimit,
                authorize: authorize,
            )
            let reply = assessment.assessment.reply ?? ""
            let proposed = OrchestratorActions.proposedSessionStart(from: reply)
            do {
                let bound = try selection.boundAction(proposed.actions)
                return .init(text: proposed.text, proposal: proposed.actions[0], bound: bound)
            } catch let failure as NewSessionTaskRequest.Failure {
                let shape = StartProposalShape(reply: reply, actions: proposed.actions)
                let fault = "\(failure) \(shape.summary)"
                OrchestrationLog.logger.notice("start proposal \(attempt) unusable: \(fault, privacy: .public)")
                firstFailure = firstFailure ?? failure
                prompt = selection.prompt + "\n\n" + shape.correction(failure)
            }
        }
        guard let fallback = Self.routingFallback(selection, routine: state.settings.routineModel) else {
            throw firstFailure ?? NewSessionTaskRequest.Failure.invalidAction
        }
        let picked = fallback.bound.provider ?? "-"
        OrchestrationLog.logger.notice("start proposal: routing rule picked \(picked, privacy: .public)")
        return fallback
    }

    /// The first candidate the assessor routing rule picks, with its model and reasoning.
    static func routingFallback(
        _ selection: NewSessionTaskRequest, routine: OrchestrationModelSelection?,
    ) -> BoundSessionStart? {
        guard selection.isAutomatic,
              let pick = automaticSessionAssessmentCandidate(selection.candidates, routine: routine),
              let candidate = selection.candidates.first(where: { $0.accountID == pick.accountID }) else { return nil }
        let action = OrchestratorAction(
            kind: .startSession, provider: candidate.provider, task: selection.task,
            account: candidate.accountID.rawValue.uuidString, model: pick.selection.model,
            reasoning: pick.selection.reasoningEffort,
        )
        guard let bound = try? selection.boundAction([action]) else { return nil }
        let effort = pick.selection.reasoningEffort ?? "-"
        let text = String(
            localized: """
            Der Orchestrator hat zweimal keinen eindeutigen Start vorgeschlagen; gewählt nach der Routingregel: \
            \(candidate.provider) · \(candidate.alias) · \(pick.selection.model) · \(effort).
            """,
            bundle: .main,
        )
        return .init(text: text, proposal: action, bound: bound)
    }
}

/// What an unusable proposal looked like: counts and flags only, never the task or reply text.
struct StartProposalShape {
    let hasBlock: Bool
    let kinds: [String]
    let linked: Bool
    let namesSession: Bool
    let replyLength: Int

    init(reply: String, actions: [OrchestratorAction]) {
        hasBlock = reply.contains(OrchestratorActions.blockStart)
        kinds = actions.map(\.kind.rawValue)
        linked = actions.contains { $0.link != nil }
        namesSession = actions.contains { $0.session != nil }
        replyLength = reply.count
    }

    var summary: String {
        "block=\(hasBlock) actions=\(kinds.count) kinds=\(kinds.joined(separator: ",")) "
            + "link=\(linked) session=\(namesSession) chars=\(replyLength)"
    }

    /// The correction the assessor gets once: what its answer contained and what is expected.
    func correction(_ failure: NewSessionTaskRequest.Failure) -> String {
        let found = kinds.isEmpty ? "keine Aktion" : "\(kinds.count) Aktion(en): \(kinds.joined(separator: ", "))"
        let extra = [linked ? "mit verknuepfen" : nil, namesSession ? "mit session" : nil].compactMap(\.self)
        return "KORREKTUR: Deine vorige Antwort war nicht verwendbar (\(failure.errorDescription ?? "")). "
            + "Sie enthielt \(found)\(extra.isEmpty ? "" : " (" + extra.joined(separator: ", ") + ")"). "
            + "Erwartet ist genau eine session_starten-Aktion ohne verknuepfen und ohne session, mit anbieter, "
            + "account, modell und reasoning genau eines Kandidaten aus der Liste."
    }
}
