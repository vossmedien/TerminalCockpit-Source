import CockpitInboxFeature
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// `cockpit_runtime_switch` with `pause` (TC#156): the same effect as the pause button of the agents
    /// page, kept across restarts, and as its "Fortsetzen". The control gate has admitted the request
    /// already (an external agent only while "Externe Agenten dürfen Sessions steuern" is on, with the
    /// control token); a tile never reaches the coordinator (`CockpitWorkerOwnership`).
    func performCoordinatorPauseRequest(_ request: RuntimeSwitchRequest, pauses: Bool) async -> RuntimeSwitchResult {
        func result(_ applied: Bool, _ line: String) -> RuntimeSwitchResult {
            .init(requestID: request.id, applied: applied ? 1 : 0, total: 1, lines: [line])
        }
        guard request.session == RuntimeSwitchRequest.coordinator, request.provider == nil,
              request.account == nil, request.model == nil, request.reasoning == nil, request.fastMode == nil
        else {
            return result(false, String(
                localized: "Pausieren betrifft nur den Koordinator und keine weitere Änderung.", bundle: .main,
            ))
        }
        guard let orchestration, orchestration.state.settings.enabled else {
            return result(false, String(localized: "Koordinator: nicht eingeschaltet, nichts geändert.", bundle: .main))
        }
        if pauses {
            CockpitRunningSessionMemory.recordExplicitOrchestrationPause()
            await orchestration.pause()
            CockpitOrchestrationLog.logger.notice(
                "coordinator paused by runtime switch \(request.id, privacy: .public)",
            )
            return result(orchestration.isPaused, String(localized: "Koordinator: pausiert.", bundle: .main))
        }
        // The coordinator only, like the automatic resume: an agent's resume never wakes the selected tiles.
        await resumeOrchestration(stillWanted: { true }, restoreInactiveSelections: false)
        let resumed = !orchestration.isPaused
        CockpitOrchestrationLog.logger.notice(
            "coordinator resume by runtime switch \(request.id, privacy: .public): \(resumed, privacy: .public)",
        )
        let refused = String(
            localized: """
            Koordinator: nicht fortgesetzt (globaler Stopp, fehlende Kontobindung oder Prüfung eines \
            importierten Verlaufs offen).
            """,
            bundle: .main,
        )
        return result(resumed, resumed ? String(localized: "Koordinator: fortgesetzt.", bundle: .main) : refused)
    }
}
