import CoreDomain
import Foundation

extension CockpitRootView {
    /// The session facts exactly as `computeSessionPresentationFacts(now:)` yields them at `now`, served
    /// by `CockpitSessionFactsStore` while nothing they read changed: per-session status reads are a
    /// lookup, not a walk over all sessions. Another window than the primary one has its own question
    /// center and view state and computes them itself.
    func sessionPresentationFacts(now: Date = Date()) -> CockpitSessionPresentationFacts {
        guard usesSessionFactsStore else { return computeSessionPresentationFacts(now: now) }
        return CockpitSessionFactsStore.shared.facts(owner: sessionFactsOwner, key: sessionFactsKey, now: now) {
            measuredSessionPresentationFacts(now: $0)
        }
    }

    /// The primary window, or the only root before any window registered.
    var usesSessionFactsStore: Bool {
        isPrimaryWindow || windowRegistry.registeredWindowIDs.isEmpty
    }

    var sessionFactsOwner: CockpitSessionFactsStore.Owner {
        .init(runtimeStore: runtimeStore, orchestration: orchestration)
    }

    /// View state and what observation does not see. `isRunning` and the pid pass through to the
    /// terminal; the observed lifecycle state follows them only with a later delegate event.
    var sessionFactsKey: CockpitSessionFactsStore.Key {
        .init(
            windowID: currentWindowID, goalRevision: sessionGoalUIRevision, tiles: workspaceTiles,
            untrackedRevision: CockpitSessionFactsInputs.untrackedRevision,
            stateChangeCount: orchestration?.sessionFactsStateRevision,
            runtimes: workspaceSessions.map { session in
                let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
                return .init(
                    id: session.id, isRunning: lifecycle?.isRunning, processIdentifier: lifecycle?.processIdentifier,
                )
            },
        )
    }
}
