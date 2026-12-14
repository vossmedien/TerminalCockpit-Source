import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature
import SessionFeature
import SwiftUI

/// Explains a tile's shown state: which report decided it and when (tile menu).
struct SessionStatusExplainer {
    let explain: @MainActor (WorkspaceSession) -> [String]
}

extension CockpitRootView {
    /// Lines for "Warum dieser Status?": the state, the deciding source with its time, and where
    /// the process runs.
    func statusExplanation(for session: WorkspaceSession) -> [String] {
        ScreenStateRuleStore.shared.refreshIfNeeded()
        // The status the sidebar and the tile show, and what the agent itself reports beneath it:
        // an open question outranks an idle agent there ("Wartet auf dich" over "bereit", 1212).
        let signals = sessionSignals(for: session)
        let activity = signals.activity
        let status = SessionStatus.resolve(signals)
        var lines = [
            String(localized: "Anzeige: \(status.title)", bundle: .main),
            String(localized: "Agent: \(Self.label(activity))", bundle: .main),
        ]
        if let cause = CockpitScopeStopLatch.shared.stopCause(
            scopeStopped: signals.isScopeStopped, session: session.id, project: session.projectID,
        ) {
            lines.append(cause)
        }
        lines += statusReasonLines(for: session, signals: signals, activity: activity)
        lines += CockpitWorkerRetention.explanation(for: session) + [processLine(session)]
        lines += SessionStatusFollowUp.lines(
            status: status,
            screen: screenMatch(session).state,
            processRunning: runningProcess(session) != nil,
            hasOpenQuestion: signals.hasOpenQuestion,
        )
        lines += ScreenStateRuleStore.shared.diagnosticLines
        return lines
    }

    private func statusReasonLines(
        for session: WorkspaceSession,
        signals: SessionStatus.Signals,
        activity: SidebarSessionActivity,
    ) -> [String] {
        var lines = resourceStatusExplanation(session, stopped: signals.isScopeStopped)
        if signals.hasOpenQuestion {
            lines.append(String(localized: "Offene Frage an dich (Fragekarte).", bundle: .main))
        }
        if signals.isLimited {
            lines.append(String(localized: "Nutzungs- oder Budgetlimit erreicht.", bundle: .main))
        }
        if signals.isGoalPaused {
            lines.append(String(localized: "Das native Goal ist pausiert.", bundle: .main))
        }
        if activity == .blocked, !signals.isGoalPaused {
            lines.append(String(
                localized: "Das native Goal ist blockiert; ohne konkrete Frage ist keine Nutzerentscheidung gemeldet.",
                bundle: .main,
            ))
        }
        if let finish = finishedStatusExplanation(session.id, goalComplete: signals.goalComplete) {
            lines.append(finish)
        }
        lines += session.isClaudeSession ? claudeSources(session, activity: activity) : codexSources(session)
        return lines
    }

    private func finishedStatusExplanation(_ id: SessionID, goalComplete: Bool) -> String? {
        CockpitGoallessFinish.explanation(
            id, goalComplete: goalComplete,
            closeMinutes: Int((orchestration?.state.settings ?? .init()).workerCloseDelay / 60),
        )
    }

    /// A goal paused while the session waits for its own active schedule (DAF35F, 19.10.2026).
    private static func scheduleWaitLine(_ sessionID: SessionID) -> String? {
        guard let wait = CockpitClaudeGoalWaits.wait(for: sessionID), let wake = wait.scheduledWake,
              wait.waitsOnSchedule() else { return nil }
        let time = wake.formatted(date: .abbreviated, time: .shortened)
        return String(localized: "Wartet auf Zeitplan (\(time)); Ziel pausiert, keine Nutzerfrage.", bundle: .main)
    }

    private func claudeSources(_ session: WorkspaceSession, activity: SidebarSessionActivity) -> [String] {
        let schedule = [Self.scheduleWaitLine(session.id)].compactMap(\.self)
        guard let resolution = ClaudeActivityMonitor.shared.resolutions[session.id] else {
            return schedule + [screenLine(session, agent: "claude")]
        }
        var lines = schedule
        switch resolution.source {
        case let .hook(event, notification):
            let detail = notification.map { "\(event) (\($0))" } ?? event
            lines.append(String(
                localized: "Quelle: Claude-Hook „\(detail)“ \(Self.time(resolution.reportedAt))",
                bundle: .main,
            ))
        case .transcript:
            lines.append(String(
                localized: "Quelle: Transkript, zuletzt geschrieben \(Self.time(resolution.reportedAt))",
                bundle: .main,
            ))
        }
        if activity == .background {
            lines.append(String(localized: "Hintergrundaufgaben laufen noch (Transkript).", bundle: .main))
        } else if activity == .waiting, !resolution.isBlocked {
            lines.append(String(localized: "Der Koordinator wartet auf eine Entscheidung.", bundle: .main))
        }
        // The pattern catalog's reading beside Claude's own report: it decides only without one,
        // and a mismatch here points at a pattern that needs a new version.
        lines.append(screenLine(session, agent: "claude"))
        return lines
    }

    /// Same order as `sidebarActivity`: a usable fresh native read outranks screen and catalog.
    private func codexSources(_ session: WorkspaceSession) -> [String] {
        let candidate = orchestration?.nativeDisplaySnapshots(observedAfter: Date().addingTimeInterval(-90))[session.id]
        let native = candidate.flatMap { OrchestrationCurrentSession.matches($0.identity, session) ? $0 : nil }
        let runtime = runtimeStore.runtime(for: session.id)
        let activity = CockpitNativeQuestions.presentationActivity(
            for: session, runtime: runtime, coordinator: native,
        )
        if let thread = activity.status, thread != "systemError",
           activity.hasActiveTurn != nil || !["unknown", "notLoaded"].contains(thread) {
            let goal = freshGoalStatus(for: session, snapshot: native) ?? "–"
            return [String(localized: "Quelle: Codex-App-Server, Thread \(thread), Goal \(goal).", bundle: .main)]
        }
        let match = screenMatch(session)
        if CodexScreenActivity.shared.waiting[session.id] != nil {
            var lines = [String(localized: "Quelle: Codex-Bildschirm zeigt eine Frage.", bundle: .main)]
            if match.source != .bundled {
                lines.append(screenLine(session, agent: "codex"))
            }
            return lines
        }
        if CodexScreenActivity.shared.working.contains(session.id) {
            var lines = [String(localized: "Quelle: Codex-Bildschirm („esc to interrupt“).", bundle: .main)]
            if match.source != .bundled {
                lines.append(screenLine(session, agent: "codex"))
            }
            return lines
        }
        return [
            String(
                localized: "Quelle: keine aktuelle native Lesung; der Sitzungskatalog belegt weder Arbeit noch Ruhe.",
                bundle: .main,
            ),
            screenLine(session, agent: "codex"),
        ]
    }

    /// The pattern catalog's reading, as a cross-check where no agent report exists.
    private func screenLine(_ session: WorkspaceSession, agent _: String) -> String {
        let match = screenMatch(session)
        let source = match.source == .bundled ? "" : ", \(match.source.label)"
        guard match.state != .unknown else {
            return String(
                localized: "Bildschirm-Muster (v\(ScreenStateCatalog.version)\(source)): nicht erkannt.",
                bundle: .main,
            )
        }
        let (version, state) = (ScreenStateCatalog.version, match.state.rawValue)
        return String(
            localized: "Bildschirm-Muster (v\(version)\(source)): \(match.rule) → \(state).",
            bundle: .main,
        )
    }

    private func screenMatch(_ session: WorkspaceSession) -> ScreenStateMatch {
        let screen = runtimeStore.runtime(for: session.id)?.lifecycle.liveScreenText ?? ""
        return ScreenStateRuleStore.shared.classify(
            screen, agent: session.isClaudeSession ? "claude" : "codex",
        )
    }

    private func runningProcess(_ session: WorkspaceSession) -> (pid: Int32, hosted: Bool)? {
        guard let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning,
              let pid = lifecycle.processIdentifier
        else { return nil }
        return (pid, lifecycle.persistenceKey != nil)
    }

    private func processLine(_ session: WorkspaceSession) -> String {
        guard let process = runningProcess(session)
        else { return String(localized: "Prozess: läuft nicht.", bundle: .main) }
        let pid = process.pid
        if process.hosted {
            return String(localized: "Prozess \(pid) im Terminal-Host, überlebt einen App-Neustart.", bundle: .main)
        }
        return String(localized: "Prozess \(pid) als Kind der App, endet mit ihr.", bundle: .main)
    }

    private static func label(_ activity: SidebarSessionActivity) -> String {
        switch activity {
        case .working: String(localized: "arbeitet", bundle: .main)
        case .background: String(localized: "Hintergrundarbeit", bundle: .main)
        case .waiting: String(localized: "wartet auf dich", bundle: .main)
        case .blocked: String(localized: "Goal blockiert", bundle: .main)
        case .idle: String(localized: "bereit", bundle: .main)
        case .stopped: String(localized: "nicht verbunden", bundle: .main)
        case .sleeping: String(localized: "Schläft", bundle: .main)
        case .resourceWaiting: String(localized: "Wartet auf Ressourcen", bundle: .main)
        case .resourceUnknown: String(localized: "Ressourcenzustand ungeklärt", bundle: .main)
        }
    }

    private static func time(_ date: Date?) -> String {
        guard let date else { return "" }
        return date.formatted(date: .omitted, time: .standard)
    }
}

/// The deterministic rest of "Warum dieser Status?": observed facts that disagree with the shown
/// status, and the next sensible step. Built from facts the tile already holds, no model judgment.
enum SessionStatusFollowUp {
    static func lines(
        status: SessionStatus,
        screen: ScreenAgentState,
        processRunning: Bool,
        hasOpenQuestion: Bool,
    ) -> [String] {
        contradictions(status: status, screen: screen, processRunning: processRunning)
            + [nextStep(status: status, hasOpenQuestion: hasOpenQuestion)].compactMap(\.self)
    }

    /// The agent's own report decides; the screen pattern is only a fallback, so a mismatch is
    /// shown as a hint and never changes the status.
    static func contradictions(status: SessionStatus, screen: ScreenAgentState, processRunning: Bool) -> [String] {
        var lines: [String] = []
        if status.isBusy, !processRunning {
            lines.append(String(
                localized: "Veraltet: Die Anzeige meldet Arbeit, der Prozess läuft aber nicht.",
                bundle: .main,
            ))
        }
        guard processRunning else { return lines }
        switch screen {
        case .blocked where status != .waiting:
            lines.append(String(
                localized: "Widerspruch: Bildschirm zeigt eine Rückfrage, kein Agentenbericht meldet sie.",
                bundle: .main,
            ))
        case .working where status == .ready || status == .done:
            lines.append(String(
                localized: "Widerspruch: Der Bildschirm zeigt Arbeit, der Agentenbericht meldet Ruhe.",
                bundle: .main,
            ))
        case .idle where status == .working:
            lines.append(String(
                localized: "Widerspruch: Der Bildschirm zeigt Ruhe, der Agentenbericht meldet Arbeit.",
                bundle: .main,
            ))
        default:
            break
        }
        return lines
    }

    static func nextStep(status: SessionStatus, hasOpenQuestion: Bool) -> String? {
        switch status {
        case .waiting where hasOpenQuestion:
            String(localized: "Nächster Schritt: Frage in der Fragekarte beantworten.", bundle: .main)
        case .waiting:
            String(localized: "Nächster Schritt: Kachel öffnen und die Anfrage im Terminal prüfen.", bundle: .main)
        case .limited, .outOfCredit:
            status == .outOfCredit ? CockpitCreditBlockedWorker.nextStep : String(
                localized: "Nächster Schritt: Limit-Reset abwarten oder über „Modell/Anbieter wechseln …“ wechseln.",
                bundle: .main,
            )
        case .blocked:
            String(
                localized: "Nächster Schritt: Voraussetzung des Goals prüfen; fortgesetzt wird nur ausdrücklich.",
                bundle: .main,
            )
        case .paused:
            String(localized: "Nächster Schritt: Das Goal ausdrücklich fortsetzen.", bundle: .main)
        case .failed:
            String(
                localized: "Nächster Schritt: Fehler im Terminal prüfen, dann im Abschnitt Prozess neu starten.",
                bundle: .main,
            )
        case .stopped:
            String(
                localized: "Nächster Schritt: Im Abschnitt Prozess neu starten oder die Kachel schließen.",
                bundle: .main,
            )
        case .scopeStopped, .sleeping, .resourceWaiting, .resourceUnknown:
            CockpitResourceState.resourceNextStep(status)
        case .checking, .unavailable:
            CockpitResourceState.connectionNextStep(status)
        case .working, .subagents, .background, .ready, .done:
            nil
        }
    }
}
