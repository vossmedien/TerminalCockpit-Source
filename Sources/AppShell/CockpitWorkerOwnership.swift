import CockpitInboxFeature
import CoreDomain
import Foundation

/// Which tiles a managed session may steer besides itself: its own linked workers, transitively,
/// never a sibling, its own lead or another lead's worker. It is the set `cockpit_session_stop`
/// stops for a managed caller (`authorizeSessionStop`). Before 10.11.2026 `cockpit_runtime_switch`
/// knew only the caller's own tile, and the vsmBooking lead could not move its workers off a
/// provider whose limit was reached.
enum CockpitWorkerOwnership {
    static func owned(by source: SessionID, links: [SessionID: WorkerLink]) -> Set<SessionID> {
        CockpitStopScope.session(source, includesWorkers: true).sessions(open: [], links: links)
    }

    /// The operator (an admitted external request or the app) names no caller, or a caller the
    /// helper passed on. A tile names itself (`CockpitControlGate.caller`): it switches its own tile or
    /// exactly one of its own workers; no scope word, no coordinator Fast mode, no caller the
    /// workspace does not know. A worker's manual stop is not the lead's to release here:
    /// `cockpit_session_reopen` does that under its own, stricter checks.
    static func authorize(
        _ request: RuntimeSwitchRequest, admitted: CockpitControlGate.Admitted, sessions: [WorkspaceSession],
        links: [SessionID: WorkerLink],
    ) throws {
        guard let caller = try CockpitControlGate.caller(admitted, named: request.caller) else { return }
        guard !RuntimeSwitchRequest.isScopeWord(request.session), request.fastMode == nil,
              sessions.contains(where: { $0.id == caller }) else { throw SessionControlRefusal.foreignTarget }
        // An unknown or shared short ID keeps its own explanation, as for every other switch request.
        let target = try TileReference.resolve(request.session, among: sessions)
        guard owned(by: caller, links: links).contains(target) else { throw SessionControlRefusal.foreignTarget }
        guard request.releaseSessionLatch != true || caller == target else {
            throw NativeControlError(RuntimeSwitchLatchDecision.leadRefusal)
        }
    }
}

extension CockpitRootView {
    /// Runs the switch only when the gate admits it and its caller may ask for it. A tile reaches
    /// only itself and its own linked workers, and that is decided before any effect: the receipt
    /// ends with the refusal.
    func authorizedRuntimeSwitch(
        _ request: RuntimeSwitchRequest, run: () async -> RuntimeSwitchResult,
    ) async -> RuntimeSwitchResult {
        do {
            try runtimeSwitchStillAdmitted(request)()
        } catch {
            return .init(requestID: request.id, applied: 0, total: 0, lines: [error.localizedDescription])
        }
        return await run()
    }

    /// The same checks again at a later effect of an admitted switch (each tile of a batch, then the
    /// coordinator), with the credentials bound when the switch began (`CockpitControlGate.credentials`).
    func runtimeSwitchStillAdmitted(_ request: RuntimeSwitchRequest) -> @MainActor @Sendable () throws -> Void {
        let credentials = CockpitControlGate.credentials
        return {
            try CockpitControlGate.$credentials.withValue(credentials) {
                try CockpitWorkerOwnership.authorize(
                    request, admitted: CockpitControlGate.admit(request), sessions: workspaceSessions,
                    links: CockpitWorkerLinks.shared.links,
                )
            }
        }
    }

    /// External coordinator switches run in their own task now; they wait for a batch's pause to end.
    func queuedCoordinatorSwitch(
        _ request: RuntimeSwitchRequest, admitted: @MainActor () throws -> Void,
    ) async -> (String, Bool) {
        guard await CockpitRuntimeSwitchQueue.acquireCoordinator() else {
            return ("Koordinator: nicht ausgeführt (gestoppt).", false)
        }
        defer { CockpitRuntimeSwitchQueue.release([CockpitRuntimeSwitchQueue.coordinatorSlot]) }
        return await admittedCoordinatorSwitch(request, admitted: admitted)
    }

    func admittedCoordinatorSwitch(
        _ request: RuntimeSwitchRequest, admitted: @MainActor () throws -> Void,
    ) async -> (String, Bool) {
        do { try admitted() } catch {
            return (String(localized: "Koordinator: \(error.localizedDescription)", bundle: .main), false)
        }
        return await switchCoordinator(request)
    }
}
