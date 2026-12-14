import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    static func configureOrchestrationExecution(_ orchestration: OrchestrationController?) {
        orchestration?.standingInstruction = { SessionStandingInstruction.current }
        orchestration?.roleInstruction = { await CockpitRoleInstructions.text(for: .orchestrator, directory: nil) }
        orchestration?.workAllowed = { !CockpitGlobalStopPolicy.shared.isStopped }
        // A Claude coordinator's 429 belongs to its Claude account, not the retained Codex binding.
        orchestration?.effectiveCoordinatorAccount = { [weak orchestration] in
            orchestration?.state.settings.modelStrategy.selection?.effectiveProvider == .claudeCode
                ? ClaudeCoordinatorAccount.account?.id : nil
        }
    }

    /// The toolbar button, ⌘⇧. and the bulk sheet: asks first while at least one session works.
    func requestGlobalStopConfirming(from source: CockpitGlobalStopConfirmation.Source = .window) {
        guard isPrimaryWindow else { return }
        let working = workspaceSessions.count { sessionStatus(for: $0).isBusy }
        guard CockpitGlobalStopConfirmation.needsConfirmation(
            working: working, alreadyStopping: globalStopController?.isStopping == true,
        ) else { return requestGlobalStop() }
        CockpitGlobalStopConfirmation.shared.pending = .init(source: source, working: working) {
            requestGlobalStop()
        }
    }

    /// The latch is acquired before any asynchronous cancellation or process discovery.
    func requestGlobalStop() {
        guard isPrimaryWindow else { return }
        if let controller = globalStopController, controller.isStopping {
            controller.requestStop()
            return
        }
        let sessions = workspaceSessions
        let controller = CockpitGlobalStopController(
            policy: .shared,
            origin: .user,
            cancelPendingWork: {
                CockpitResourceComposition.shared.cancelAllStarts()
                rememberGlobalStopSelection(sessions)
                automation?.stop()
                CockpitTypingLock.cancelPending()
                discardDeferredDelegations(sessions: nil, project: nil)
                orchestration?.invalidateAllWork()
                summaries.cancelAll()
                historySummary?.cancel()
            },
            actionSources: [
                .init(id: "orchestrator") {
                    guard let orchestration else { return [] }
                    return [
                        .init(id: .init(kind: .producer, binding: "orchestrator")) {
                            await orchestration.cancelNativeWorkAfterGlobalStop()
                        },
                    ]
                },
                .init(id: "workspace") {
                    sessions.flatMap { session in globalStopActions(for: session) }
                },
            ],
        )
        globalStopController = controller
        controller.requestStop()
        Task {
            let report = await controller.stop()
            showGlobalStopReport(report)
        }
    }

    private func showGlobalStopReport(_ report: CockpitGlobalStopReport) {
        projectNotice = .init(
            title: report.failures.isEmpty
                ? String(localized: "Alle Aktionen gestoppt", bundle: .main)
                : String(localized: "Stop unvollständig", bundle: .main),
            message: report.failures.isEmpty
                ? String(localized: "Automatische Starts und Zustellungen bleiben gesperrt.", bundle: .main)
                : String(
                    localized: "Einige Prozesse konnten nicht bestätigt beendet werden. Die Startsperre bleibt aktiv.",
                    bundle: .main,
                ),
        )
    }

    func globalStopActions(for session: WorkspaceSession) -> [CockpitGlobalStopAction] {
        let binding = "\(session.accountID.rawValue)/\(session.id.rawValue)/\(session.threadID ?? "")"
        let runtime = runtimeStore.runtime(for: session.id)
        var actions: [CockpitGlobalStopAction] = [
            .init(id: .init(kind: .frontend, binding: binding)) {
                // Retained stop captures native descendants before terminating the frontend.
                try await CockpitPersistentTerminals.stopRetainedFrontend(for: session)
            },
            .init(id: .init(kind: .frontend, binding: "local/" + binding)) {
                if let runtime, runtime.lifecycle.isRunning {
                    try await runtime.lifecycle.stop()
                }
            },
        ]
        if !session.isClaudeSession {
            actions.append(.init(id: .init(kind: .backend, binding: binding)) {
                try await endSessionServerIfPresent(session)
            })
        }
        // An OpenCode turn runs on the tile's own server, which outlives the TUI. Every stop path
        // (control stop, project stop, global STOP) uses these actions, so the turn ends here
        // (review 8, blocker 2).
        if session.isOpenCodeSession, let thread = session.threadID {
            let home = openCodeHomeOverride
            let account = session.accountID
            actions.append(.init(id: .init(kind: .backend, binding: "opencode/" + binding)) {
                await interruptOpenCodeTurn(session, thread: thread, home: home, account: account)
            })
        }
        // The tile's own service ends with the tile, on every stop path including a pause
        // (review 8, point 5).
        if session.isOpenCodeSession {
            let home = openCodeHomeOverride
            let account = session.accountID
            actions.append(.init(id: .init(kind: .backend, binding: "opencode-service/" + binding)) {
                _ = await OpenCodeSessionSupport.stopTileService(
                    tile: session.id, model: session.model, home: home, account: account,
                )
            })
        }
        return actions
    }

    private func rememberGlobalStopSelection(_ sessions: [WorkspaceSession]) {
        let defaults = UserDefaults.cockpit
        CockpitRunningSessionMemory.recordOrchestrationRunning(
            orchestration?.state.settings.enabled == true && orchestration?.isPaused == false
                && !CockpitRunningSessionMemory.isOrchestrationPausedByUser,
        )
        let running = sessions.filter { runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true }
        // Keep a separate restoration selection; ordinary automatic-start markers must be empty.
        if !running.isEmpty {
            CockpitGlobalStopGoalMemory.record(running: running, defaults: defaults)
            defaults.set(running.map(\.id.rawValue.uuidString), forKey: "cockpit.global-stop.last-running")
            defaults.set(
                Array(CockpitRunningSessionMemory.goalsToResume()).map(\.uuidString),
                forKey: "cockpit.global-stop.last-active-goals",
            )
        }
        CockpitRunningSessionMemory.isOrchestrationPausedByUser = true
        defaults.set(true, forKey: "cockpit.sessions.stopped-by-user")
        for key in [
            CockpitRunningSessionMemory.key,
            CockpitRunningSessionMemory.activeGoalsKey,
            CockpitRunningSessionMemory.observedActiveGoalsKey,
            CockpitTurnContinuation.key,
        ] {
            defaults.set([String](), forKey: key)
        }
        CockpitTurnContinuation.cutOff.removeAll()
    }

    func releaseGlobalStop() {
        guard isPrimaryWindow, globalStopController?.isStopping != true else { return }
        do {
            try CockpitGlobalStopPolicy.shared.releaseAfterExplicitUserAction()
            UserDefaults.cockpit.set(false, forKey: "cockpit.sessions.stopped-by-user")
            if sessionsRunningBeforeStop.isEmpty {
                projectNotice = .init(
                    title: String(localized: "Sperre aufgehoben", bundle: .main),
                    message: String(
                        localized: "Es waren keine laufenden Sessions für den Wiederanlauf gespeichert.",
                        bundle: .main,
                    ),
                )
                Task { await resumeCoordinatorRunningBeforeGlobalStop() }
            } else {
                restartSessionsRunningBeforeStop()
            }
        } catch { showSessionError(error) }
    }

    func resumeCoordinatorRunningBeforeGlobalStop() async {
        let defaults = UserDefaults.cockpit
        guard defaults.bool(forKey: CockpitRunningSessionMemory.orchestrationRunningKey),
              let permit = CockpitGlobalStopPolicy.shared.workPermit() else { return }
        if orchestration?.isPaused == false {
            CockpitRunningSessionMemory.recordOrchestrationRunning(false)
            return
        }
        // Keep the coordinator paused while the remembered terminals are restored. An explicit
        // resume during that batch clears this marker through the normal resume path.
        await resumeOrchestration(stillWanted: {
            CockpitGlobalStopPolicy.shared.isCurrent(permit)
                && defaults.bool(forKey: CockpitRunningSessionMemory.orchestrationRunningKey)
        }, restoreInactiveSelections: false)
        if orchestration?.isPaused == false {
            CockpitRunningSessionMemory.recordOrchestrationRunning(false)
        }
    }
}
