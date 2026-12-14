import CoreDomain
import OrchestrationFeature

extension CockpitRootView {
    /// The tile a worker's `link` names. An unknown name and an ambiguous one fail apart, the ambiguous
    /// one with its candidates: a second start of the same request used to see the first attempt's tile
    /// as a further match of a project name and only said "nicht eindeutig".
    func requireOriginalParent(_ link: String, origin: SessionID?) throws -> WorkspaceSession {
        let running = workspaceSessions.filter { runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true }
        let match = OrchestratorSessionMatch.resolve(link, origin: origin, all: workspaceSessions, running: running)
        return try Self.originalParent(match, link: link, all: workspaceSessions)
    }

    nonisolated static func originalParent(
        _ match: OrchestratorSessionMatch.Result, link: String, all: [WorkspaceSession],
    ) throws -> WorkspaceSession {
        switch match {
        case let .session(session):
            return session
        case let .ambiguous(ids):
            let candidates = ids.map { id in
                let short = SessionDisplayName.shortID(id)
                return all.first { $0.id == id }.map { "\($0.project) · \($0.session) (\(short))" } ?? short
            }
            throw NativeControlError(
                "Originalparent ist nicht eindeutig: „\(link)“ passt auf \(candidates.joined(separator: ", ")); "
                    + "nenne die Kachel-ID als link.",
            )
        case .none:
            throw NativeControlError("Originalparent „\(link)“ nicht gefunden; nenne die Kachel-ID als link.")
        }
    }
}
