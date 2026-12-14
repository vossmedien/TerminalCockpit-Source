import CockpitInboxFeature
import CoreDomain
import Foundation
import OpenCodeAdapter
import PersistenceAPI
import TerminalAPI

/// OpenCode workers in ordinary Cockpit tiles (ADR 0039). The tile runs the OpenCode TUI in the
/// worker's worktree with the brief as its first prompt: `--prompt` submits by itself, and text the
/// Cockpit types later (follow-ups, the restart continuation) is handled like the user's (probed in a
/// pty with 1.19.3). OpenCode has a native goal since 2.2.5 (`POST /api/session/{id}/command` with
/// `name: goal`): the start observation sets it through the provisioned goal plugin and reads it back
/// before the worker counts as started; the lead's acceptance of `cockpit_report` still ends the work.
extension CockpitRootView {
    func launchOpenCodeWorker(
        project: PersistedProject, directory: String, model requested: String?, account: AccountID?,
        permissions: SessionPermissionConfiguration, reservedSessionID: SessionID?,
        start: (
            brief: String?, startsInPlan: Bool,
            sync: @MainActor () throws -> Void, async: (@MainActor @Sendable () async throws -> Void)?,
        ),
    ) async throws -> SessionID {
        guard OpenCodeSessionSupport.workersEnabled else {
            throw WorkerUnavailable(reason: String(
                localized: "OpenCode-Worker sind vorübergehend ausgeschaltet. Nichts gestartet.", bundle: .main,
            ))
        }
        let (brief, startsInPlan, authorizeLaunch, authorizeAsyncLaunch) = start
        // A fresh login state before the choice; the synchronous rule reads only the cache.
        await OpenCodeWorkTargets.shared.refresh()
        let tileID = reservedSessionID ?? SessionID()
        // Choice and reservation in one main-actor step: a second start sees this account as busy until the
        // tile is installed (then the tile itself occupies it) or the start fails.
        let workerAccount = try reserveOpenCodeStartAccount(explicit: account, tile: tileID)
        defer { OpenCodeAccountReservations.release(tileID) }
        // The plan chose the model (`openCodeWorkerSelection`); a launch without one never picks a default.
        guard let model = requested else {
            throw OrchestratorActionError.providerUnavailable(WorkerProvider.opencode.title)
        }
        let isCustomer = CockpitCustomerProjects.isCustomer(project, settings: orchestration?.state.settings)
        try OpenCodeSessionSupport.requireWorker(
            isCustomerProject: isCustomer, model: model, catalog: OpenCodeFreeModels.shared.models,
        )
        let permit = try scopeWorkPermit(reservedSessionID, project.id)
        _ = try reservedSessionID.map { try claimReservedWorkerID($0) }
        // The role file first: the launch's inline config lists it (`OpenCodeRoleInstructions`).
        let worktree = URL(fileURLWithPath: directory)
        try await prepareOpenCodeRole(tileID, account: workerAccount, directory: worktree, isWorker: true)
        // A real launch is the only place that writes and rotates the service digest.
        let configuration = try await OpenCodeSessionSupport.launchConfiguration(
            .interactive(prompt: brief), directory: worktree, model: model, tileID: tileID,
            environment: ClaudeSessionSupport.loginEnvironment(), writesServiceDigest: true, account: workerAccount,
            placesWorker: true, startsInPlan: startsInPlan,
        )
        let session = Self.openCodeTile(
            project: project, directory: directory, model: model, permissions: permissions, tileID: tileID,
            account: workerAccount,
        )
        let authorize = resourceLaunchAuthorization(
            session.accountID, sessionID: reservedSessionID, projectID: project.id, permit: permit,
            additional: authorizeLaunch,
        )
        try authorize()
        try await installOpenCodeTile(
            session, configuration: configuration, authorize: authorize, async: authorizeAsyncLaunch,
        )
        return tileID
    }

    /// The tile the launch installs: launch line, optional model route and the session itself.
    static func openCodeTile(
        project: PersistedProject, directory: String, model: String,
        permissions: SessionPermissionConfiguration, tileID: SessionID,
        account: AccountID,
    ) -> WorkspaceSession {
        var transcript: [TerminalPreviewLine] = [.init(text: "$ opencode --model \(model)", tone: .accent)]
        if let route = OpenCodeWorkerRouteNotice.line(for: model) {
            transcript.append(.init(text: route, tone: .secondary))
        }
        return WorkspaceSession(
            id: tileID, threadID: nil, projectID: project.id, accountID: account,
            project: project.name, session: "OpenCode · \(model)",
            account: OpenCodeSessionSupport.alias(of: account),
            model: model, reasoning: OpenCodeSessionSupport.effort, permissions: permissions, path: directory,
            activity: .starting, transcript: transcript, provider: .openCode,
        )
    }

    private func installOpenCodeTile(
        _ session: WorkspaceSession, configuration: TerminalLaunchConfiguration,
        authorize: @escaping @MainActor () throws -> Void,
        async authorizeAsync: (@MainActor @Sendable () async throws -> Void)?,
    ) async throws {
        guard windowRegistry.claim(session.id, for: currentWindowID) else {
            throw SessionCommandUIError.sessionOwnedByAnotherWindow
        }
        guard let runtime = runtimeStore.add(session) else {
            windowRegistry.release(session.id, for: currentWindowID)
            throw SessionCommandUIError.runtimeUnavailable
        }
        let previousTiles = workspaceTiles
        do {
            try await runtime.replaceDescriptor(
                session, configuration: configuration,
                stillWanted: { _ in Self.launchStillWanted(authorize, kind: "opencode") },
                authorizeLaunch: authorizeAsync,
            )
            workspaceSessions.append(session)
            workspaceTiles.addVisible(session)
            guard await persistSessionsAndTiles() else { throw SessionCommandUIError.persistenceUnavailable }
            SessionGridCreationArrangement.shared.created(session, previousTiles: previousTiles)
        } catch {
            workspaceTiles = previousTiles
            workspaceSessions.removeAll { $0.id == session.id }
            await runtime.shutdown()
            runtimeStore.remove(session.id)
            windowRegistry.release(session.id, for: currentWindowID)
            throw error
        }
        await reconcileSupervision()
    }

    /// The brief went in as the TUI's first prompt, so the journal records it submitted instead of
    /// queueing it for typing; acceptance follows once OpenCode's own session shows exactly that input.
    func submitOpenCodeBrief(_ record: NativeInstructionRecord, tile: SessionID, goal: String?) async {
        let journal = NativeInstructionJournal.shared, intentID = record.receipt.intentID
        guard record.receipt.phase == .waiting else { return }
        do {
            try await journal.transition(intentID, to: .sending)
            try await journal.transition(
                intentID, to: .submitted, detail: "Als erster Auftrag der OpenCode-TUI übergeben; Annahme offen.",
            )
        } catch {
            CockpitOrchestrationLog.logger.notice("opencode brief not recorded: \(intentID, privacy: .public)")
            return
        }
        observeOpenCodeStart(intentID: intentID, tile: tile, brief: record.text, goal: goal)
    }

    /// Reads OpenCode's session list and export with the tile's own environment until its session and
    /// first message appear, binds both at once, and then makes the goal exist through the goal
    /// plugin's command API. The two phases are independent (review 7, blocker 3): a slow or failing
    /// goal never delays the identity the report needs, and a goal failure is reported visibly instead
    /// of only in a log line. An accepted first message alone is no evidence that the assigned goal
    /// runs, and nothing else ever created that goal (review 5, blocker 4).
    ///
    /// The observation ends with its tile (K2, F2): every stop path ends the tile's service through
    /// `OpenCodeSessionSupport.stopTileService`, which cancels the task registered here, so no read,
    /// goal command or failure report runs for a stopped tile.
    private func observeOpenCodeStart(intentID: String, tile: SessionID, brief: String, goal: String?) {
        let since = Date().addingTimeInterval(-OpenCodeSessionSupport.startWindow)
        let token = UUID()
        let task = Task {
            await runOpenCodeStartObservation(intentID: intentID, tile: tile, brief: brief, goal: goal, since: since)
            OpenCodeStartObservations.finish(tile, token: token)
        }
        OpenCodeStartObservations.track(tile, token: token, task: task)
    }

    private func runOpenCodeStartObservation(
        intentID: String, tile: SessionID, brief: String, goal: String?, since: Date,
    ) async {
        guard let session = workspaceSessions.first(where: { $0.id == tile }),
              let lookup = try? await OpenCodeSessionSupport.tileConfiguration(
                  tile: tile, model: session.model, directory: URL(fileURLWithPath: session.path),
                  account: session.accountID,
              ) else { return }
        let home = OpenCodeSessionSupport.home(for: session.accountID)
        let goalStatePath = OpenCodeSessionSupport.goalStatePath(
            for: session.accountID, tile: tile,
        )
        // Both phases share one liveness: a stop after the identity phase saw the service running ends
        // the goal phase silently, with no goal failure and no limit read (K2 follow-up).
        await OpenCodeStartObservationFlow(
            lookup: lookup, since: since, brief: brief, goal: goal, home: home, goalStatePath: goalStatePath,
        ).run(
            bind: { await bindOpenCodeIdentity($0, intentID: intentID, tile: tile) },
            report: { await reportOpenCodeStartFailure($0, tile: tile, intentID: intentID, kind: $1) },
            // A limit in the turn is read from the session export, recorded for the next start and
            // shown on the tile (review 7, W1). No new watcher: the read happens where the start
            // already reads the session.
            finished: { await noteOpenCodeLimitIfPresent(lookup: lookup, sessionID: $0, tile: tile) },
        )
    }

    /// Reads the finished turn once and notes a provider limit: the next automatic start takes the Go
    /// model (same provider family) and the other OpenCode account, and the tile says why. The read goes
    /// through the tile's own running service; a tile whose service already ended is not read (F2).
    func noteOpenCodeLimitIfPresent(lookup: TerminalLaunchConfiguration, sessionID: String, tile: SessionID) async {
        let data = await readOpenCodeStore(lookup) { lookup in
            OpenCodeSessionLookup.export(
                executable: lookup.executable, environment: lookup.environment,
                directory: lookup.workingDirectory, sessionID: sessionID,
            )
        }
        // Only the saving mode uses a limit (free → Go, other account); the everyday mode must not
        // change its account choice because of it (review 8, point 8).
        guard orchestration?.state.settings.effectiveSpendingMode == .saving,
              let data, OpenCodeSessionLookup.hasLimit(in: data),
              let session = workspaceSessions.first(where: { $0.id == tile }) else { return }
        OpenCodeFreeLimitState.note(ifLimitIn: "usage limit", account: session.accountID)
        replaceWorkspaceSession(session.appendingTranscriptLine(.init(
            text: "Gratismodell am Limit: der nächste Start nimmt das Go-Modell (gleicher Anbieter), "
                + "nach dem Reset wieder gratis.", tone: .warning,
        )))
        await persistSessionsAndTiles()
    }

    /// A start or goal problem is visible where the work runs (the tile) and where the lead reads the
    /// delegation (its receipt), not only in the log.
    private func reportOpenCodeStartFailure(
        _ failure: String, tile: SessionID, intentID: String, kind: String,
    ) async {
        CockpitOrchestrationLog.logger.error(
            "opencode \(kind, privacy: .public) failed for \(intentID, privacy: .public): \(failure, privacy: .public)",
        )
        if let current = workspaceSessions.first(where: { $0.id == tile }) {
            let label = kind == "goal" ? "Goal nicht gesetzt" : "Start nicht bestätigt"
            replaceWorkspaceSession(current.appendingTranscriptLine(.init(
                text: "\(label): \(failure)",
                tone: .warning,
            )))
            await persistSessionsAndTiles()
        }
        guard intentID.hasPrefix("worker-handoff:") else { return }
        DelegationInbox.standard.noteWorkerAttention(
            id: String(intentID.dropFirst("worker-handoff:".count)),
            reason: (kind == "goal" ? "Goal nicht gesetzt: " : "Start nicht bestätigt: ") + failure,
        )
    }

    func bindOpenCodeIdentity(_ identity: OpenCodeSessionIdentity, intentID: String, tile: SessionID) async {
        guard let current = workspaceSessions.first(where: { $0.id == tile }),
              current.threadID == nil || current.threadID == identity.sessionID else { return }
        replaceWorkspaceSession(current.withOpenCodeThread(identity.sessionID))
        await persistSessionsAndTiles()
        _ = try? await NativeInstructionJournal.shared.transition(
            intentID, to: .accepted, detail: "OpenCode-Sitzung zeigt den Auftrag als erste Nachricht.",
            observedThreadID: identity.sessionID, nativeTurnID: identity.firstUserMessageID,
        )
        CockpitOrchestrationLog.logger.info(
            "opencode start bound \(intentID, privacy: .public) session \(identity.sessionID, privacy: .public)",
        )
    }
}

/// The running start observations by tile (K2, F2). A stop of the tile cancels them; a finished
/// observation removes itself. Main-actor state: registration and cancellation never race.
@MainActor
enum OpenCodeStartObservations {
    private static var tasks: [SessionID: [UUID: Task<Void, Never>]] = [:]

    static func track(_ tile: SessionID, token: UUID, task: Task<Void, Never>) {
        tasks[tile, default: [:]][token] = task
    }

    static func finish(_ tile: SessionID, token: UUID) {
        tasks[tile]?[token] = nil
        if tasks[tile]?.isEmpty == true {
            tasks[tile] = nil
        }
    }

    /// Cancels every observation of the tile. Called by each stop path before its service ends.
    static func cancel(_ tile: SessionID) {
        tasks.removeValue(forKey: tile)?.values.forEach { $0.cancel() }
    }

    static func isObserving(_ tile: SessionID) -> Bool {
        tasks[tile] != nil
    }
}
