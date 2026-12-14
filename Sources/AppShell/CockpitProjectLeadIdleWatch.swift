import BoardFeature
import CoreDomain
import Foundation
import PersistenceAPI
import SessionFeature

/// How an idle board lead is reached, through paths that exist already: no wake, switch or account choice of
/// its own. A lead whose account the worker rule releases (exhausted or at its reserve,
/// `releasesAccountIntent`) is first moved by the automatic limit switch, with the limit pass's candidates and
/// choice. Only the wake path switches underneath a sleep record (`switchSleepingSessionForQuota`, Codex); a
/// sleep it cannot switch and the reserve holds stays held, since the reserve is never bypassed.
enum CockpitIdleLeadWake {
    /// Why the Cockpit leaves a lead where it is; the event waits for it, the notice names the reason.
    enum Hold: Equatable {
        /// The user stopped the lead's tile: only the user resumes it.
        case stopped
        /// Exhausted or at its reserve, and no switch moved it: the reserve is never bypassed.
        case limit
        /// Billed per use: automatic work never runs there (ADR 0055 point 21).
        case perUse

        /// A stable name for the log, independent of the type's reflection.
        var logLabel: String {
            switch self {
            case .stopped: "stopped"
            case .limit: "limit"
            case .perUse: "perUse"
            }
        }
    }

    enum Start: Equatable {
        /// Running: the queued event reaches it.
        case deliver
        /// A resumable sleep: the existing wake (ADR 0042).
        case wake
        /// Stopped without a sleep to resume: reopened on its original thread (`reopenProjectLead`), unless its
        /// account holds it then (`reopenHold`).
        case reopen
        /// Left where it is: the event waits, the notice says why.
        case held(Hold)

        var logLabel: String {
            switch self {
            case .deliver: "deliver"
            case .wake: "wake"
            case .reopen: "reopen"
            case let .held(hold): "held(\(hold.logLabel))"
            }
        }
    }

    struct Plan: Equatable {
        var switchesAccount: Bool
        var start: Start

        var logLabel: String {
            "switchesAccount \(switchesAccount), start \(start.logLabel)"
        }
    }

    /// `busy`: a running lead in a turn (`SessionStatus.mayBeBusy`) is never switched underneath it; it gets the
    /// event after its turn, and a real limit stays the limit pass's. `tileStopped`: the user's own stop.
    static func plan(
        running: Bool, busy: Bool = false, resumableSleep: Bool, limited: Bool, sleepWakeSwitches: Bool,
        reserveHeld: Bool, tileStopped: Bool = false,
    ) -> Plan {
        if tileStopped {
            return Plan(switchesAccount: false, start: .held(.stopped))
        }
        if resumableSleep, !running {
            let held = limited && !sleepWakeSwitches && reserveHeld
            return Plan(switchesAccount: false, start: held ? .held(.limit) : .wake)
        }
        if running {
            return Plan(switchesAccount: limited && !busy, start: .deliver)
        }
        return Plan(switchesAccount: limited, start: .reopen)
    }

    /// Whether a stopped lead stays closed after the switch step: a switch it needed that did not happen, or
    /// the account it is on now holds automatic work (`accountHold`). A launch before its first usage reading
    /// passes by itself; the next wake tries again.
    static func reopenHold(needsSwitch: Bool, switched: Bool, accountHold: CockpitLeadAccountHold?) -> Hold? {
        if needsSwitch, !switched {
            return .limit
        }
        switch accountHold {
        case nil: return nil
        case .perUse: return .perUse
        case .reserve, .unverified: return .limit
        }
    }

    static func noticeText(
        repository: String, waiting: [BoardItem], idleSince: Date, now: Date, wakes: Int, hold: Hold?,
        lines: [BoardPulseLine] = [],
    ) -> String {
        let text = BoardLeadWatch.alarmText(
            repository: repository, waiting: waiting, idleSince: idleSince, now: now, wakes: wakes, lines: lines,
        )
        switch hold {
        case nil: return text
        case .stopped:
            return text + "\nDie Lead-Kachel ist angehalten; das Cockpit setzt sie nicht selbst fort. Den Lead "
                + "fortsetzen, damit er die Tickets besetzt."
        case .limit:
            return text + "\nDer Lead steht auf einem Konto an seinem Limit oder seiner Reserve, und kein Wechsel "
                + "hat ihn umgestellt; die Reserve umgeht das Cockpit nie. Reserve freigeben, Kontingent abwarten "
                + "oder den Lead selbst fortsetzen."
        case .perUse:
            return text + "\nDer Lead läuft auf einem nutzungsabhängig abgerechneten Konto; dort startet das "
                + "Cockpit keine automatische Arbeit. Den Lead selbst fortsetzen oder umstellen."
        }
    }
}

extension CockpitRootView {
    /// Open tickets that wait for the lead of a board project (`BoardLeadWatch.waiting`) and none of its workers
    /// running: the lead is woken, every `BoardLeadWatch.wakePause` again while nothing happens, and after
    /// `BoardLeadWatch.noticeAfterWakes` wakes without activity the user gets one visible notice. A global or
    /// project stop counts as busy: nothing wakes under it. Called by the board slot.
    func watchIdleBoardProjects(items: [BoardItem], projects: [CockpitBoardProject], now: Date = Date()) async {
        let states = CockpitBoardLeadWatch.load()
        // A repository not resolved in this pass (folder or origin unreadable for now) keeps its state.
        let resolved = Set(projects.map { $0.repository.lowercased() })
        var next = states.filter { !resolved.contains($0.key) }
        let open = workingSessionIDs()
        let reserved = Set(CockpitBoardLeadBindings.shared.book.entries.filter { $0.boundAt == nil }
            .map { $0.reference.repository.lowercased() })
        for entry in projects {
            let (repository, project, key) = (entry.repository, entry.project, entry.repository.lowercased())
            let names = Set(([key] + entry.aliases).map { $0.lowercased() })
            let waiting = BoardLeadWatch.waiting(items, repository: repository, aliases: entry.aliases, live: open)
                .filter { item in
                    guard let session = item.binding.flatMap({ UUID(uuidString: $0.sessionID) }) else { return true }
                    return !CockpitScopeStopLatch.shared.isStopped(session: SessionID(rawValue: session))
                }
            let stopped = CockpitGlobalStopPolicy.shared.isStopped
                || CockpitScopeStopLatch.shared.isStopped(project: project.id)
            let busy = stopped || !reserved.isDisjoint(with: names)
                || boardWorkerRuns(repositories: names, project: project.id, items: items, open: open)
            let activity = CockpitBoardLeadWatch.activity(of: project.id, links: CockpitWorkerLinks.shared.links)
            let step = BoardLeadWatch.step(
                states[key] ?? .init(), waiting: waiting, workerRunning: busy, activity: activity, now: now,
            )
            if step.state != BoardLeadWatchState() {
                next[key] = step.state
            }
            if step.wake {
                let lines = CockpitBoardPulse.shared.wakeLines(waiting, repository: repository, now: now)
                let text = BoardLeadWatch.wakeText(repository: repository, waiting: waiting, lines: lines)
                if await !wakeIdleBoardLead(project: project.id, repository: repository, text: text) {
                    await orchestration?.noteInChat(text, visible: true)
                }
            }
            if step.alarm, let since = step.state.idleSince {
                let wakes = step.state.wakeCount ?? BoardLeadWatch.noticeAfterWakes
                await noticeIdleBoardProject(entry, waiting: waiting, since: since, wakes: wakes, now: now)
            }
        }
        CockpitBoardLeadWatch.save(next)
    }

    /// The one notice: visible in the orchestrator's chat and as the user's banner on the lead's tile.
    private func noticeIdleBoardProject(
        _ entry: CockpitBoardProject, waiting: [BoardItem], since: Date, wakes: Int, now: Date,
    ) async {
        let lead = orchestration?.projectLead(for: entry.project.id).flatMap { projectLeadSession($0) }
        let text = CockpitIdleLeadWake.noticeText(
            repository: entry.repository, waiting: waiting, idleSince: since, now: now, wakes: wakes,
            hold: lead.flatMap(idleLeadHold),
            lines: CockpitBoardPulse.shared.wakeLines(waiting, repository: entry.repository, now: now),
        )
        await orchestration?.noteInChat(text, visible: true)
        CockpitSessionNotices.post(
            .init(kind: .stalled, title: "\(entry.project.name): Tickets liegen", body: text), sessionID: lead?.id,
            topic: lead == nil ? "board-idle-\(entry.repository.lowercased())" : nil,
        )
        CockpitOrchestrationLog.logger.notice("board idle notice: \(entry.repository, privacy: .public)")
    }

    private func idleLeadPlan(_ lead: WorkspaceSession) -> CockpitIdleLeadWake.Plan {
        CockpitIdleLeadWake.plan(
            running: runtimeStore.runtime(for: lead.id)?.lifecycle.isRunning == true,
            busy: sessionStatus(for: lead).mayBeBusy,
            resumableSleep: CockpitResourceComposition.shared.wakesForInput(lead.id),
            limited: releasesAccountIntent(lead.accountID), sleepWakeSwitches: sleepWakeNeedsAccountSwitch(lead),
            reserveHeld: CockpitAccountWorkReserve.shared.blocked[lead.accountID] != nil,
            tileStopped: scopeStopped(lead),
        )
    }

    /// Why the lead stays where it is now, for the notice: a stopped lead still on a limited account was not
    /// moved by the wakes before it.
    private func idleLeadHold(_ lead: WorkspaceSession) -> CockpitIdleLeadWake.Hold? {
        let plan = idleLeadPlan(lead)
        switch plan.start {
        case let .held(hold): return hold
        case .deliver: return nil
        // The wake path itself never wakes a lead on an account billed per use (`sleepWakeHeld`).
        case .wake: return accountHold(lead.accountID) == .perUse ? .perUse : nil
        case .reopen:
            return CockpitIdleLeadWake.reopenHold(
                needsSwitch: plan.switchesAccount, switched: false, accountHold: accountHold(lead.accountID),
            )
        }
    }

    /// Queues `text` for the project's bound lead and brings the lead to it (`CockpitIdleLeadWake`). Without a
    /// resolvable lead binding the intake path decides by repository; false when no lead is known.
    private func wakeIdleBoardLead(project: ProjectID, repository: String, text: String) async -> Bool {
        guard let binding = orchestration?.projectLead(for: project), let lead = projectLeadSession(binding) else {
            return await wakeBoardIntakeLead(repository: repository, text: text)
        }
        let plan = idleLeadPlan(lead)
        // The switch keeps tile, thread and queue; a failed one leaves the lead where it is, the event waits.
        let switched = plan.switchesAccount ? await switchIdleBoardLead(lead, running: plan.start == .deliver) : false
        CockpitWorkerLinks.shared.queue(text, for: lead.id, sender: .cockpit)
        var hold: CockpitIdleLeadWake.Hold?
        switch plan.start {
        case .deliver: break
        case let .held(reason): hold = reason
        case .wake: wakeSleepingTargetForDelivery(lead.id)
        case .reopen:
            // After a switch the binding names the new account; reopen what is bound now, unless it holds.
            guard let current = orchestration?.projectLead(for: project), let now = projectLeadSession(current)
            else { break }
            hold = CockpitIdleLeadWake.reopenHold(
                needsSwitch: plan.switchesAccount, switched: switched, accountHold: accountHold(now.accountID),
            )
            if hold == nil {
                await reopenIdleBoardLead(current, repository: repository)
            }
        }
        CockpitOrchestrationLog.logger.notice("""
        board idle lead of \(repository, privacy: .public) woken: \(plan.logLabel, privacy: .public), \
        hold \(hold?.logLabel ?? "none", privacy: .public)
        """)
        return true
    }

    private func reopenIdleBoardLead(_ binding: ProjectLeadBinding, repository: String) async {
        do { _ = try await reopenProjectLead(binding, requestID: UUID()) } catch {
            CockpitOrchestrationLog.logger.notice("""
            board idle lead of \(repository, privacy: .public) not reopened: \
            \(String(error.localizedDescription.prefix(200)), privacy: .public)
            """)
        }
    }

    /// The automatic limit switch for one lead: the limit pass's candidates and choice, applied through the
    /// one runtime path that also rebinds the lead to its new account. A running lead is switched only at rest:
    /// `early` re-checks that after the switch's own reads, so a turn starting meanwhile is not interrupted.
    private func switchIdleBoardLead(_ lead: WorkspaceSession, running: Bool) async -> Bool {
        await refreshFallbackGroupCatalogs(sources: [lead.accountID])
        let candidates = await limitSwitchCandidates(for: lead, base: limitSwitchCandidates())
        guard let choice = limitSwitchChoice(for: lead, candidates: candidates) else {
            let id = lead.id.rawValue.uuidString
            CockpitOrchestrationLog.logger.notice("board idle lead \(id, privacy: .public): no switch target")
            return false
        }
        return await applyLimitSwitch(lead, choice: choice, early: running)
    }

    /// The open sessions that may be working: a worker with the hang line does not count (TC#421).
    private func workingSessionIDs() -> Set<String> {
        Set(openSessions().map { $0.id.rawValue.uuidString.lowercased() }).subtracting(CockpitHungWorkers.sessions(
            links: CockpitWorkerLinks.shared.links, externalLinks: CockpitWorkerLinks.shared.externalLinks,
        ))
    }

    /// A worker of the project runs: a delegated or external worker tile that has not reported, or a ticket
    /// in „In Arbeit“ bound to an open session (TC#317).
    private func boardWorkerRuns(
        repositories: Set<String>, project: ProjectID, items: [BoardItem], open: Set<String>,
    ) -> Bool {
        CockpitBoardLeadWatch.hasRunningWorker(
            repositories: repositories, project: project, items: items, open: open,
            links: CockpitWorkerLinks.shared.links, externalLinks: CockpitWorkerLinks.shared.externalLinks,
        )
    }
}
