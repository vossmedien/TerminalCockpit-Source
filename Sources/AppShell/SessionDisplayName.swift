import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

/// How the chat, receipts and the coordinator name a tile. Titles repeat (two "FillIt" tiles of
/// one project); a repeated title carries the first six characters of the tile ID.
enum SessionDisplayName {
    static func label(for session: WorkspaceSession, among sessions: [WorkspaceSession]) -> String {
        let title = "\(session.project) · \(session.session)"
        let twins = sessions.filter { $0.id != session.id && title == "\($0.project) · \($0.session)" }
        return twins.isEmpty ? title : title + " · " + shortID(session.id)
    }

    /// How many sessions carry each title: one count serves the labels of a whole list, where `label(for:among:)`
    /// per row compared every pair (build 1909: 15 main-thread samples in the insight entries, TC#81 E5f).
    static func titleCounts(_ sessions: [WorkspaceSession]) -> [String: Int] {
        sessions.indices.reduce(into: [:]) { counts, index in
            counts["\(sessions[index].project) · \(sessions[index].session)", default: 0] += 1
        }
    }

    static func label(for session: WorkspaceSession, titleCounts: [String: Int]) -> String {
        let title = "\(session.project) · \(session.session)"
        return titleCounts[title, default: 0] > 1 ? title + " · " + shortID(session.id) : title
    }

    private static let manualTitlesKey = "cockpit.sessions.manual-titles"

    static func rememberManualTitle(_ title: String, for id: SessionID, defaults: UserDefaults = .cockpit) {
        var titles = defaults.dictionary(forKey: manualTitlesKey) as? [String: String] ?? [:]
        titles[id.rawValue.uuidString] = title.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(titles, forKey: manualTitlesKey)
    }

    static func hasManualTitle(_ id: SessionID, defaults: UserDefaults = .cockpit) -> Bool {
        defaults.dictionary(forKey: manualTitlesKey)?[id.rawValue.uuidString] != nil
    }

    static func isPlaceholder(_ title: String, for session: WorkspaceSession) -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty || isTechnicalTitle(title) || (WorkspaceSession.isGeneratedCodexTitle(title)
            && (title == "Codex" || title == "Codex · \(session.model)"))
            || [
                "Claude",
                "DeepSeek",
                "OpenCode",
                "Neue Session",
                "New Session",
                String(localized: "Neue Session", bundle: .main),
                "Claude · \(ClaudeSessionSupport.title(for: session.model))",
                "DeepSeek · \(session.model)",
                "OpenCode · \(session.model)",
            ]
            .contains(title)
            || session.threadID.map { title == "Session \($0.prefix(8))" } == true
    }

    static func suggestedTitle(
        for session: WorkspaceSession, nativeTitle: String? = nil, task: String? = nil,
        projectLead: ProjectLeadBinding? = nil,
        defaults: UserDefaults = .cockpit,
    ) -> String? {
        let manual = (defaults
            .dictionary(forKey: manualTitlesKey) as? [String: String])?[session.id.rawValue.uuidString]
        guard manual != session.session, isPlaceholder(session.session, for: session) else { return nil }
        for candidate in [boundLeadTitle(for: session, binding: projectLead), nativeTitle, task].compactMap(\.self) {
            let title = candidate.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !isPlaceholder(title, for: session) else { continue }
            return abbreviatedTitle(title)
        }
        return isTechnicalTitle(session.session) ? String(localized: "Neue Session", bundle: .main) : nil
    }

    /// Match Cockpit's generated opening text, including titles already shortened to 64 characters.
    /// Broad words such as "Anbieterwechsel" alone remain ordinary user task names.
    private static func isTechnicalTitle(_ text: String) -> Bool {
        let text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return [
            "Projekt-Lead-Rollenauftrag (ereignisgesteuert):",
            "Du bist der dauerhafte Projekt-Lead.",
            "Du koordinierst dieses Projekt direkt",
            "Anbieterwechsel Claude → ",
            "[Cockpit] Ergebnis der Delegation ",
            "[Terminal Cockpit · Orchestrator – nicht vom Nutzer;",
            "[Terminal Cockpit · Cockpit – nicht vom Nutzer;",
            "[Terminal Cockpit · Notiz einer anderen Session –",
            "Auftrag vom Terminal-Cockpit-Orchestrator",
            "Create-only-Goalauftrag für diese gebundene Sitzung:",
            // The bounded native goal of an over-long assignment (`CockpitScheduledWorkerPayload`).
            "autonomous-worker/v1 ",
            "scheduled-worker/v2 ",
        ].contains { text.hasPrefix($0) }
            || (text.hasPrefix(ProjectLeadGoal.prefix)
                && (text.contains("Erste Anfrage:") || text.contains("Dauerhafte Projektkoordination")))
    }

    private static func boundLeadTitle(for session: WorkspaceSession, binding: ProjectLeadBinding?) -> String? {
        guard let binding, binding.projectID == session.projectID, binding.sessionID == session.id,
              binding.accountID == session.accountID, binding.historyAccountID == session.effectiveHistoryAccountID,
              binding.threadID == session.threadID else { return nil }
        return "Projekt-Lead · \(session.project)"
    }

    /// `providerGoal` is the tile's current goal where Codex's thread Goal read does not reach (Claude's
    /// `/goal`, the OpenCode plugin); `assignment` is the goal or task the Cockpit started the worker
    /// with. Both are keyed by the tile, so every start path and provider names its tile the same way.
    static func observedTitle(
        for session: WorkspaceSession, catalog: ProjectSessionReference?,
        goal: CockpitNativeGoalObservation.Observation?, task: OrchestrationTask?,
        projectLead: ProjectLeadBinding? = nil, providerGoal: String? = nil, assignment: String? = nil,
        worker: WorkerTileTitle.Input? = nil, defaults: UserDefaults = .cockpit,
    ) -> String? {
        // TC#227: a delegated worker is named from ticket and result; only a name the user gave stays.
        if let worker, let title = WorkerTileTitle.title(worker, project: session.project) {
            return hasManualTitle(session.id, defaults: defaults) || title == session.session ? nil : title
        }
        let catalog = catalog.flatMap {
            $0.threadID == session.threadID && $0.account.id == session.accountID ? $0 : nil
        }
        let goal = goal.flatMap { observation in
            let binding = observation.reference
            return binding.sessionID == session.id && binding.accountID == session.accountID
                && binding.historyAccountID == session.effectiveHistoryAccountID
                && binding.threadID == session.threadID && binding.workingDirectory == session.path
                ? observation.goal?.objective : nil
        } ?? providerGoal
        let task = task.flatMap {
            !$0.isArchived && $0.responsibleSession.map { OrchestrationCurrentSession.matches($0, session) } == true
                ? $0 : nil
        }
        if !isPlaceholder(session.session, for: session) {
            // Only a title derived from the recorded native Goal or start assignment may follow a
            // replaced goal. A native name or any manual title marker keeps the user's naming choice.
            let recorded = [task.flatMap { $0.source.kind == .nativeGoal ? $0.source.goal : nil }, assignment]
            guard recorded.contains(where: { $0.map(abbreviatedTitle) == session.session }),
                  !hasManualTitle(session.id, defaults: defaults),
                  catalog?.title != session.session,
                  let goal, !isPlaceholder(goal, for: session) else { return nil }
            let title = abbreviatedTitle(goal)
            return title == session.session ? nil : title
        }
        return suggestedTitle(
            for: session, nativeTitle: catalog?.title,
            task: [goal, task?.source.goal, assignment, catalog?.lastTask].compactMap(\.self).first {
                !isPlaceholder($0, for: session)
            }, projectLead: projectLead, defaults: defaults,
        )
    }

    /// Claude shows a long stored goal in its shortened `/goal` wording; the full wording names the tile.
    @MainActor static func claudeGoal(shown: String?, stored: String?) -> String? {
        guard let shown else { return stored }
        let sent = stored.map { String(CockpitClaudeGoals.command(for: $0).dropFirst("/goal ".count)) }
        return sent.map { CockpitSessionInputs.sameGoal(shown, $0) } == true ? stored : shown
    }

    private static func abbreviatedTitle(_ text: String) -> String {
        let title = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return title.count > 64 ? String(title.prefix(63)) + "…" : title
    }

    /// The first goal observation and the newest task of each session, indexed once per titles pass:
    /// searched per session, with a copy of the coordinator state each time, the pass was
    /// O(sessions × tasks) (1718 sample: 1,026 sessions and 1,098 tasks, ~160 ms of main thread).
    static func titleInputs(
        goals: [CockpitNativeGoalObservation.Observation], tasks: [OrchestrationTask],
    ) -> (goals: [SessionID: CockpitNativeGoalObservation.Observation], tasks: [SessionID: OrchestrationTask]) {
        var newest: [SessionID: OrchestrationTask] = [:]
        for task in tasks {
            if let id = task.responsibleSession?.sessionID {
                newest[id] = task
            }
        }
        let first = Dictionary(goals.map { ($0.reference.sessionID, $0) }, uniquingKeysWith: { first, _ in first })
        return (first, newest)
    }

    static func shortID(_ id: SessionID) -> String {
        String(id.rawValue.uuidString.prefix(6))
    }

    /// One tile's naming evidence as the main actor read it.
    struct TitleInput: Sendable {
        let session: WorkspaceSession
        let catalog: ProjectSessionReference?
        let goal: CockpitNativeGoalObservation.Observation?
        let task: OrchestrationTask?
        let projectLead: ProjectLeadBinding?
        let providerGoal: String?
        let assignment: String?
        var worker: WorkerTileTitle.Input?
    }

    /// A new title for tile `id`, worked out while it was named `from` with `binding` in `projectID`.
    struct ObservedTitle: Equatable, Sendable {
        let id: SessionID
        let from: String
        let title: String
        let binding: RuntimeSwitchSourceBinding
        let projectID: ProjectID
    }

    static func observedTitles(_ inputs: [TitleInput], defaults: UserDefaults = .cockpit) -> [ObservedTitle] {
        inputs.compactMap { input in
            let session = input.session
            guard let title = observedTitle(
                for: session, catalog: input.catalog, goal: input.goal, task: input.task,
                projectLead: input.projectLead, providerGoal: input.providerGoal, assignment: input.assignment,
                worker: input.worker, defaults: defaults,
            ), title != session.session else { return nil }
            return ObservedTitle(
                id: session.id, from: session.session, title: title,
                binding: RuntimeSwitchSourceBinding(session), projectID: session.projectID,
            )
        }
    }
}

extension CockpitRootView {
    /// Reuse already-read original-thread evidence; naming never sends input or mutates its Goal. The inputs
    /// are gathered here, the titles worked out off the main actor (build 1909: 38 main-thread samples in
    /// `observedTitle` per pass, TC#81 E5f); a tile renamed in between keeps its new name.
    func refreshWorkspaceSessionTitles() async {
        guard isPrimaryWindow else { return }
        let inputs = workspaceSessionTitleInputs()
        let titles = await Task.detached(priority: .utility) { SessionDisplayName.observedTitles(inputs) }.value
        if applyObservedTitles(titles) {
            await persistSessionsAndTiles()
        }
    }

    func workspaceSessionTitleInputs() -> [SessionDisplayName.TitleInput] {
        let assignments = workerAssignments()
        let workers = workerTileTitleInputs()
        let (goals, tasks) = SessionDisplayName.titleInputs(
            goals: CockpitNativeGoalObservation.latestGoals, tasks: orchestration?.state.tasks ?? [],
        )
        return workspaceSessions.map { session in
            SessionDisplayName.TitleInput(
                session: session, catalog: sessionCatalogController.reference(for: session),
                goal: goals[session.id], task: tasks[session.id],
                projectLead: orchestration?.projectLead(for: session.projectID),
                providerGoal: titleGoal(of: session), assignment: assignments[session.id],
                worker: workers[session.id],
            )
        }
    }

    /// Renames each tile whose name, runtime binding and project are still the ones the title was worked out
    /// from (a switch or new thread during the detached pass must not inherit the old binding's title).
    func applyObservedTitles(_ titles: [SessionDisplayName.ObservedTitle]) -> Bool {
        var changed = false
        for observed in titles {
            guard let index = workspaceSessions.firstIndex(where: { $0.id == observed.id }),
                  workspaceSessions[index].session == observed.from,
                  workspaceSessions[index].projectID == observed.projectID,
                  RuntimeSwitchSourceBinding(workspaceSessions[index]) == observed.binding else { continue }
            let session = workspaceSessions[index]
            let named = session.renamed(to: observed.title, at: session.updatedAt)
            workspaceSessions[index] = named
            runtimeStore.runtime(for: session.id)?.updateDescriptor(named)
            changed = true
        }
        return changed
    }

    /// The goal Claude shows (or the Cockpit drives) and the OpenCode plugin goal; Codex and DeepSeek
    /// tiles come through the bound thread Goal read instead.
    private func titleGoal(of session: WorkspaceSession) -> String? {
        if session.isOpenCodeSession {
            return CockpitNativeGoalObservation.openCodeGoal(for: session)?.objective
        }
        guard session.isClaudeSession else { return nil }
        return SessionDisplayName.claudeGoal(
            shown: ClaudeActivityMonitor.shared.goalObservation(for: session)?.objective,
            stored: CockpitClaudeGoals.goal(for: session.id),
        )
    }

    /// The goal, or else the task, each worker tile was started with: linked workers and the
    /// orchestrator's own (external delegations, chats); the newest record of a tile wins.
    private func workerAssignments() -> [SessionID: String] {
        var newest: [SessionID: (at: Date, goal: String)] = [:]
        func note(_ tile: SessionID?, _ at: Date?, _ goal: String?) {
            let at = at ?? .distantPast
            guard let tile, let goal, at >= newest[tile]?.at ?? .distantPast else { return }
            newest[tile] = (at, goal)
        }
        for worker in CockpitOrchestratorWorkers.all().values {
            note(worker.tile.map(SessionID.init(rawValue:)), worker.startedAt, worker.handoff?.goal)
        }
        for (tile, link) in CockpitWorkerLinks.shared.links {
            note(tile, link.startedAt, link.handoff?.goal)
        }
        return newest.mapValues(\.goal)
    }
}
