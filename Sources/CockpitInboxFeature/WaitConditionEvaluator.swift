import Foundation

/// What the app knows about wait targets at one pass. The composition root fills it from the inbox,
/// the release channel and its sessions; this module reads no release state of its own.
public struct WaitConditionFacts: Sendable {
    public struct Delegation: Equatable, Sendable {
        public let state: ExternalDelegationReceipt.State
        public let projectID: String?
        public let requesterSessionID: String?

        public init(state: ExternalDelegationReceipt.State, projectID: String?, requesterSessionID: String?) {
            self.state = state
            self.projectID = projectID
            self.requesterSessionID = requesterSessionID
        }
    }

    public let delegation: @Sendable (String) -> Delegation?
    /// The release channel of the repository holding this working directory.
    public let release: @Sendable (String) -> WaitConditionReleaseFact?
    /// Whether the waiting tile is open, asked with the lowercased session ID; compare without case.
    public let waiterExists: @Sendable (String) -> Bool

    public init(
        delegation: @escaping @Sendable (String) -> Delegation?,
        release: @escaping @Sendable (String) -> WaitConditionReleaseFact?,
        waiterExists: @escaping @Sendable (String) -> Bool,
    ) {
        self.delegation = delegation
        self.release = release
        self.waiterExists = waiterExists
    }

    public static func delegation(_ receipt: ExternalDelegationReceipt?) -> Delegation? {
        receipt.map { .init(state: $0.state, projectID: $0.projectID, requesterSessionID: $0.requesterSessionID) }
    }
}

/// The one decision for an open wait: keep it, or settle it with an optional wake-up input.
public enum WaitConditionDecision: Equatable, Sendable {
    case keep
    case settle(WaitCondition.Outcome, observedState: String?, wake: String?)
}

public enum WaitConditionEvaluator {
    /// Reaching the target beats the deadline: a target met while the app was closed counts as met.
    public static func decide(
        _ condition: WaitCondition, facts: WaitConditionFacts, now: Date,
    ) -> WaitConditionDecision {
        guard condition.isOpen else { return .keep }
        // A tile missing at one pass (tiles still restoring after a launch) is not yet gone: the wait
        // stays until its deadline and only then ends without delivery.
        guard facts.waiterExists(condition.waiterSessionID) else {
            return now >= condition.deadline ? .settle(.waiterGone, observedState: nil, wake: nil) : .keep
        }
        let probe = probe(condition, facts: facts)
        if let reached = probe.reached {
            let wake = probe.silent ? nil
                : WaitConditionWake.text(condition, outcome: .satisfied, state: reached, now: now)
            return .settle(.satisfied, observedState: reached, wake: wake)
        }
        guard now >= condition.deadline else { return .keep }
        let state = probe.current ?? "unbekannt"
        return .settle(
            .expired, observedState: state,
            wake: WaitConditionWake.text(condition, outcome: .expired, state: state, now: now),
        )
    }

    private struct Probe {
        var reached: String?
        var current: String?
        /// The target's own message already wakes the waiter (a lead's report, a note).
        var silent = false
    }

    private static func probe(_ condition: WaitCondition, facts: WaitConditionFacts) -> Probe {
        switch condition.kind {
        case .delegation:
            guard let fact = facts.delegation(condition.target),
                  fact.projectID == nil || fact.projectID?.lowercased() == condition.waiterProjectID.lowercased()
            else { return Probe() }
            let state = fact.state.rawValue
            guard WaitCondition.delegationEndStates.contains(fact.state) else { return Probe(current: state) }
            let ownReport = fact.requesterSessionID?.lowercased() == condition.waiterSessionID
                && [.reported, .forwarded].contains(fact.state)
            return Probe(reached: state, current: state, silent: ownReport)
        case .releaseCandidate:
            let progress = WaitCondition.releaseProgress(
                target: condition.target, fact: facts.release(condition.workingDirectory),
            )
            return Probe(reached: progress.reached, current: progress.current)
        case .note:
            // Settled when the app routes the note (`settleNoteWaits`); only the deadline is read here.
            return Probe(current: "keine Notiz")
        }
    }
}
