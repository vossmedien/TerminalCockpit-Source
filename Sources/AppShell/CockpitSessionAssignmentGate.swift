import CoreDomain
import Foundation
import OrchestrationFeature

/// Which sessions a supervision pass hands to `assignSessions` (ADR 0043, P4). Every pass assigned
/// all ~580 sessions, each scanning all tasks (sample of build 1616: ~2.7 % of the main thread at
/// rest), although a session that already has an active task changes nothing while neither the
/// orchestration state nor its context changed. Such sessions are left out after a pass that changed
/// nothing; sessions without an active task, which may wait for a runtime read, after `untaskedInterval`.
@MainActor
enum CockpitSessionAssignmentGate {
    private static var settled: (state: OrchestrationState, contexts: [OrchestrationSessionContext])?

    /// Sessions without an active task whose unchanged context stayed unassigned: they wait for a
    /// runtime read of archived Goal history in every pass (1709: `assignSessions` ~4 % of the main
    /// thread at rest). Such a session is offered again after `untaskedInterval` or a context change.
    static let untaskedInterval: TimeInterval = 60
    private static var untasked: [SessionID: (context: OrchestrationSessionContext, nextAt: Date)] = [:]

    static func contexts(
        _ contexts: [OrchestrationSessionContext], state: OrchestrationState, now: Date = Date(),
    ) -> [OrchestrationSessionContext] {
        let tasked = taskedSessions(state)
        let due = contexts.filter { context in
            guard !tasked.contains(context.identity.sessionID),
                  let entry = untasked[context.identity.sessionID] else { return true }
            return entry.context != context || entry.nextAt <= now
        }
        guard let settled, settled.state == state,
              settled.contexts == contexts.filter({ tasked.contains($0.identity.sessionID) })
        else { return due }
        return due.filter { !tasked.contains($0.identity.sessionID) }
    }

    /// After a pass: only one that left the state as it found it proves its tasked sessions settled.
    /// `offered`: the contexts the pass actually handed to `assignSessions`; only their deadline
    /// renews, so a session skipped by a pass that crossed its deadline is offered by the next one.
    static func record(
        _ contexts: [OrchestrationSessionContext], offered: [OrchestrationSessionContext]? = nil,
        state: OrchestrationState, unchanged: Bool, now: Date = Date(),
    ) {
        let tasked = taskedSessions(state)
        settled = unchanged ? (state, contexts.filter { tasked.contains($0.identity.sessionID) }) : nil
        let attempted = Set((offered ?? contexts).map(\.identity.sessionID))
        var next: [SessionID: (context: OrchestrationSessionContext, nextAt: Date)] = [:]
        for context in contexts where !tasked.contains(context.identity.sessionID) {
            let id = context.identity.sessionID
            if attempted.contains(id) {
                next[id] = (context, now.addingTimeInterval(untaskedInterval))
            } else if let entry = untasked[id] {
                next[id] = entry
            }
        }
        untasked = next
    }

    private static func taskedSessions(_ state: OrchestrationState) -> Set<SessionID> {
        Set(state.tasks.lazy.filter { !$0.isArchived }.compactMap { $0.responsibleSession?.sessionID })
    }
}
