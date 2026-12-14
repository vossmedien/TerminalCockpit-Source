import CoreDomain
import Foundation

extension OrchestrationController {
    /// An intervention counts as unanswered once the session changed this often without the
    /// coordinator seeing its effect; it then no longer blocks new recommendations.
    static let unprovenRevisionLimit = 2

    /// Closes delivered interventions whose effect never showed up in the session's later work.
    /// Without this, a single unproven intervention kept every later recommendation for the task
    /// an observation, also in steer mode.
    func closeUnprovenInterventions(for task: OrchestrationTask) {
        for index in state.journal.indices where state.journal[index].taskID == task.id
            && [.accepted, .unknown].contains(state.journal[index].deliveryState)
            && task.snapshot.revision - state.journal[index].sourceRevision >= Self.unprovenRevisionLimit {
            state.journal[index].deliveryState = .superseded
            state.journal[index].outcome = String(
                localized: "Wirkung nicht belegt; durch den neueren Stand der Session abgelöst.", bundle: .main,
            )
            state.journal[index].updatedAt = Date()
        }
    }

    /// Whether a finding adds a journal entry: an empty proposal is none, and the same proposal
    /// again without a newer session state repeats what the journal already says.
    func recordsProposal(_ proposal: String, for task: OrchestrationTask) -> Bool {
        guard !proposal.isEmpty, !Self.saysNoIntervention(proposal) else { return false }
        guard let last = state.journal.last(where: { $0.taskID == task.id }) else { return true }
        let repeated = Self.normalized(last.proposal) == Self.normalized(proposal)
        return !repeated || (last.sourceRevision < task.snapshot.revision && last.deliveryState != .notRequested)
    }

    /// One-time cleanup of journals written before these rules: observations without text go.
    func removeEmptyObservations() -> Bool {
        let before = state.journal.count
        state.journal.removeAll { $0.deliveryState == .notRequested && Self.normalized($0.proposal).isEmpty }
        return state.journal.count != before
    }

    /// The coordinator sometimes writes "no intervention needed" into the proposal instead of
    /// leaving it empty; steer mode then typed that into the session.
    static func saysNoIntervention(_ proposal: String) -> Bool {
        let text = normalized(proposal)
        return ["kein eingriff", "keine intervention", "kein handlungsbedarf", "keine aktion", "no intervention"]
            .contains { text.hasPrefix($0) }
    }

    static func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
