import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// A runtime switch into a stopped tile failed deep inside the handoff with "CockpitScopeStopError 0"
/// and an "unconfirmed" result (c0e0c001, Codex lead without quota, 17.10.2026). The latch is now
/// decided before any effect: refused with its reason, or released once on explicit request.
enum RuntimeSwitchLatchDecision: Equatable {
    case proceed
    case release
    case refuse(String)

    static func decide(
        sessionLatched: Bool, projectStopped: Bool, releaseRequested: Bool, exactSession: Bool,
        byLead: Bool = false,
    ) -> Self {
        if projectStopped {
            return .refuse(String(
                localized: """
                Projekt ist gestoppt; ein Projektstopp wird beim Laufzeitwechsel nie gelöst. \
                Nichts umgestellt.
                """,
                bundle: .main,
            ))
        }
        guard sessionLatched else { return .proceed }
        // A lead never releases its worker's latch here (`CockpitWorkerOwnership`): name its real ways.
        if byLead {
            return .refuse(leadRefusal)
        }
        guard releaseRequested, exactSession else {
            return .refuse(String(
                localized: """
                Kachel ist manuell gestoppt (Stoppsperre). Für die Übergabe ihrer offenen Arbeit an einen \
                anderen Anbieter genau diese Kachel-ID mit release_session_latch=true senden. Nichts umgestellt.
                """,
                bundle: .main,
            ))
        }
        return .release
    }

    /// The one answer a lead gets for its stopped worker, with or without release_session_latch (TC#99).
    static var leadRefusal: String {
        String(
            localized: """
            Kachel ist manuell gestoppt (Stoppsperre). Die Stoppsperre eines Workers löst sein Lead nicht per \
            Laufzeitwechsel, sondern mit cockpit_session_reopen (release_session_latch=true), sofern der Worker \
            seinen Erstauftrag quittiert hat; sonst setzt der Nutzer die Kachel in der App fort. Danach ist der \
            Wechsel möglich. Nichts umgestellt.
            """,
            bundle: .main,
        )
    }

    /// The caller the owner rule resolves (`CockpitControlGate.caller`): a tile's origin, else the named
    /// caller. Asking for another tile than itself makes it that tile's lead; the operator names none.
    static func asksForOther(_ request: RuntimeSwitchRequest, target: SessionID) -> Bool {
        let caller: UUID? = if case let .managed(sessionID) = request.origin {
            UUID(uuidString: sessionID)
        } else {
            request.caller.flatMap(UUID.init(uuidString:))
        }
        return caller.map { $0 != target.rawValue } ?? false
    }

    /// Only a request naming one tile is decided before the switch: a collective one keeps its own
    /// per-tile receipts. The named tile may be a full or a short ID.
    static func decidesUpFront(session: String, ids: [SessionID]) -> Bool {
        !RuntimeSwitchRequest.isScopeWord(session) && ids.count == 1
    }
}

extension CockpitRootView {
    /// nil lets the switch run; a line refuses it before any effect. A release is logged as an audit line.
    func applyRuntimeSwitchLatch(_ request: RuntimeSwitchRequest, ids: [SessionID]) -> String? {
        let latch = CockpitScopeStopLatch.shared
        // Collective switches keep their per-tile receipts; only an exact tile is decided up front.
        guard RuntimeSwitchLatchDecision.decidesUpFront(session: request.session, ids: ids) else { return nil }
        for id in ids {
            guard let session = workspaceSessions.first(where: { $0.id == id }) else { continue }
            let projectStopped = latch.isStopped(project: session.projectID)
            let decision = RuntimeSwitchLatchDecision.decide(
                sessionLatched: !projectStopped && latch.blocks(session: id, project: session.projectID),
                projectStopped: projectStopped, releaseRequested: request.releaseSessionLatch == true,
                exactSession: true, byLead: RuntimeSwitchLatchDecision.asksForOther(request, target: id),
            )
            switch decision {
            case .proceed: continue
            case let .refuse(reason): return "\(session.project) · \(session.session): \(reason)"
            case .release:
                do {
                    try latch.releaseSession(id, project: session.projectID)
                    let tile = id.rawValue.uuidString
                    CockpitOrchestrationLog.logger.notice(
                        "runtime switch \(request.id, privacy: .public) released session latch \(tile, privacy: .public)",
                    )
                } catch {
                    return "\(session.project) · \(session.session): \(error.localizedDescription)"
                }
            }
        }
        return nil
    }
}
