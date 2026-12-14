import CoreDomain
import Foundation
import ProjectFeature
import ReleaseChannelFeature

extension CockpitRootView {
    /// The first focus of an accepted result while this window shows it restarts the close delay, so a
    /// result the user just looked at stays for the full delay. False when the tile is in focus but its
    /// acceptance contract is not current: focusing then restarts nothing, and the hold names the contract.
    func recordWorkerFocus(
        _ session: WorkspaceSession, link: WorkerLink, goal: SessionGoalSnapshot?, now: Date,
    ) async -> Bool {
        guard appearsActive, focusedSessionID == session.id.rawValue,
              let marker = CockpitFinishedWorkerClosure.presentationMarker(
                  session, link: link, goal: goal, workAccepted: true,
              ), !CockpitFinishedWork.presentation.focusDelayElapsed(
                  sessionID: session.id, marker: marker, delay: 0, now: now,
              ) else { return true }
        guard let contract = try? await finishedWorkerContract(session, link: link, goal: goal),
              await contract.isCurrent(), session.isClaudeSession || goal?.native.map(contract.matchesGoal) == true
        else { return false }
        if appearsActive, focusedSessionID == session.id.rawValue {
            CockpitFinishedWork.presentation.recordFocus(sessionID: session.id, marker: marker, focused: true, now: now)
        }
        return true
    }

    /// Nil once the close delay of this accepted result has passed: counted from the report, or from the
    /// first focus when that came later. User decision 26.10.2026 replaces TC-FOCUS-CLOSE (20.10.): an
    /// accepted worker closes after the delay even if its tile was never focused; a tile in focus still
    /// never closes. Otherwise what holds the tile, for "Warum dieser Status?".
    func closeDelayHold(
        _ session: WorkspaceSession, link: WorkerLink, goal: SessionGoalSnapshot?, now: Date,
    ) -> String? {
        guard CockpitFinishedWorkerClosure.isDue(link, goal: goal?.state, now: now, workAccepted: true) else {
            return "Ergebnis oder Ziel nicht abgeschlossen"
        }
        guard let marker = CockpitFinishedWorkerClosure.presentationMarker(
            session, link: link, goal: goal, workAccepted: true,
        ) else { return "Ergebnis keiner Abnahme zugeordnet" }
        let delay = (orchestration?.state.settings ?? .init()).workerCloseDelay
        guard delay.isFinite, delay >= 0, let reportedAt = link.reportedAt else {
            return "keine gültige Schließfrist"
        }
        let focusedAt = CockpitFinishedWork.presentation.focusedAt(sessionID: session.id, marker: marker)
        let closesAt = Self.workerClosesAt(
            reportedAt: reportedAt, focusedAt: focusedAt, lastInput: lastWorkerInput(session.id), delay: delay,
        )
        return now >= closesAt ? nil : "Frist bis \(closesAt.formatted(date: .omitted, time: .shortened))"
    }

    /// The latest key, delivered message or own user turn of the tile, whoever sent it.
    func lastWorkerInput(_ id: SessionID) -> Date? {
        [
            sessionInputAt(id),
            ClaudeActivityMonitor.shared.userTurns[id],
            orchestration?.liveSnapshots[id]?.lastUserTurnAt,
        ]
        .compactMap(\.self).max()
    }

    /// The delay runs from the report; a later first focus or a later input restarts it. Before
    /// 27.10.2026 any input after the report held the tile for good, so a Cockpit notice into a finished
    /// worker kept it open indefinitely.
    static func workerClosesAt(
        reportedAt: Date,
        focusedAt: Date?,
        lastInput: Date? = nil,
        delay: TimeInterval,
    ) -> Date {
        max(reportedAt, focusedAt ?? reportedAt, lastInput ?? reportedAt).addingTimeInterval(delay)
    }
}

extension CockpitFinishedWorkerClosure {
    /// Input after the report holds the tile only for the close delay after that input, not for good.
    static func inputSettled(_ link: WorkerLink?, lastInput: Date?, delay: TimeInterval, now: Date) -> Bool {
        guard link?.reportedAt != nil else { return false }
        if inputPrecedesReport(link, lastInput: lastInput) {
            return true
        }
        guard let lastInput, delay.isFinite, delay >= 0 else { return false }
        return now.timeIntervalSince(lastInput) >= delay
    }
}
