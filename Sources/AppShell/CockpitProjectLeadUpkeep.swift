import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI

/// Upkeep attempts that may change a session; each runs at most once per session and app run.
@MainActor
enum CockpitProjectLeadUpkeepMemory {
    static var reopened = Set<SessionID>()
    static var aligned = Set<SessionID>()

    static func shouldAlign(_ lead: WorkspaceSession, tasks: [OrchestrationTask]) -> Bool {
        !aligned.contains(lead.id) && !tasks.contains { task in
            task.modelStrategy.kind == .fixed && !task.isArchived
                && task.responsibleSession.map { OrchestrationCurrentSession.matches($0, lead) } == true
        }
    }
}

/// The account and conversation a tile showed before the Cockpit replaced them on the same tile.
/// It proves a lead's switch in every direction (Codex↔Claude, account changes), not only the
/// Codex-to-Claude handoff that `CockpitProviderOrigins` records.
@MainActor
enum CockpitTilePredecessors {
    struct Identity: Codable, Equatable {
        let accountID: AccountID
        let threadID: String
        /// Why the Cockpit switched away from it, when the switching path said so; nil in older records.
        var reason: String?
    }

    static let key = "cockpit.sessions.tile-predecessors"
    /// Bounded: a lead switched more often between two upkeep rounds than this is not rebound, and a
    /// worker's launch binding is proven through at most this many switches of its tile.
    static let limit = 16
    /// The reason a switch in progress gives for the replacement it is about to make (limit failover,
    /// requested runtime switch); taken by the next `note` of that tile.
    static var pendingReasons: [SessionID: String] = [:]

    /// Runs a switch that gives `reason` for the replacements it makes on these tiles.
    static func switching<Result>(
        _ ids: [SessionID], reason: String, _ body: () async -> Result,
    ) async -> Result {
        for id in ids {
            pendingReasons[id] = reason
        }
        defer {
            for id in ids {
                pendingReasons[id] = nil
            }
        }
        return await body()
    }

    static func note(_ old: WorkspaceSession, replacedBy new: WorkspaceSession, defaults: UserDefaults = .cockpit) {
        guard old.id == new.id, let thread = old.threadID,
              old.accountID != new.accountID || old.threadID != new.threadID else { return }
        var stored = all(defaults)
        var list = stored[old.id.rawValue.uuidString] ?? []
        list.removeAll { $0.accountID == old.accountID && $0.threadID == thread }
        list.append(.init(
            accountID: old.accountID,
            threadID: thread,
            reason: pendingReasons.removeValue(forKey: old.id),
        ))
        stored[old.id.rawValue.uuidString] = Array(list.suffix(limit))
        if let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: key)
        }
    }

    static func showed(
        _ tile: SessionID, accountID: AccountID, threadID: String, defaults: UserDefaults = .cockpit,
    ) -> Bool {
        identities(of: tile, defaults: defaults).contains { $0.accountID == accountID && $0.threadID == threadID }
    }

    static func identities(of tile: SessionID, defaults: UserDefaults = .cockpit) -> [Identity] {
        all(defaults)[tile.rawValue.uuidString] ?? []
    }

    /// Predecessors of tiles that left the workspace; a live tile keeps its bounded list.
    @discardableResult
    static func retain(sessions: Set<SessionID>, defaults: UserDefaults = .cockpit) -> Int {
        var stored = all(defaults)
        let dropped = stored.keys.filter { key in
            guard let uuid = UUID(uuidString: key) else { return true }
            return !sessions.contains(SessionID(rawValue: uuid))
        }
        guard !dropped.isEmpty else { return 0 }
        for key in dropped {
            stored[key] = nil
        }
        if let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: key)
        }
        return dropped.count
    }

    private static let decoded = DefaultsDecodeCache<[String: [Identity]]>()

    /// Read for every tile of each session snapshot; decoded once per stored value.
    private static func all(_ defaults: UserDefaults) -> [String: [Identity]] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return decoded.value(data, defaults: defaults) {
            try JSONDecoder().decode([String: [Identity]].self, from: $0)
        } ?? [:]
    }
}

extension CockpitRootView {
    /// Keeps a bound lead usable while its project works: a lead handed to another provider is
    /// bound to its new conversation, a lead whose tile is gone frees the project for a new lead,
    /// a stopped lead is reopened, and a running lead follows the coordinator's runtime.
    func keepProjectLeadUsable(_ binding: ProjectLeadBinding, project: PersistedProject) async {
        if projectLeadSession(binding) == nil {
            await followLeadTileGone(binding)
            return
        }
        guard let lead = projectLeadSession(binding) else { return }
        releaseClosedLeadLock(lead)
        guard await !adoptAssignedProjectLead(binding) else { return }
        guard !scopeStopped(lead),
              hasLiveProjectWork(in: project.id) || runtimeStore.runtime(for: lead.id)?.lifecycle.isRunning == true
        else { return }
        if runtimeStore.runtime(for: lead.id)?.lifecycle.isRunning != true {
            guard accountHold(lead.accountID) == nil,
                  CockpitProjectLeadUpkeepMemory.reopened.insert(lead.id).inserted else { return }
            _ = try? await reopenProjectLead(binding, requestID: UUID())
            return
        }
        // The existing report queue owns this event. Upkeep must not move its recipient while it waits.
        guard !hasWaitingProjectLeadHandback(binding) else { return }
        await alignProjectLeadRuntime(lead)
    }

    private func followLeadTileGone(_ binding: ProjectLeadBinding) async {
        guard let controller = orchestration else { return }
        if let session = workspaceSessions.first(where: { $0.id == binding.sessionID }) {
            await rebindHandedOffProjectLead(session)
        } else if !NativeInstructionJournal.shared.records.values.contains(where: {
            $0.receipt.projectLead == binding && [.waiting, .sending].contains($0.receipt.phase)
                && !Self.followsAnyLead($0.receipt)
        }) {
            // The tile no longer exists; its history and Goal stay, a new lead takes over.
            try? await controller.retireObsoleteProjectLead(binding) {
                guard !workspaceSessions.contains(where: { $0.id == binding.sessionID }) else {
                    throw ProjectLeadBindingError.invalid
                }
            }
        }
    }

    /// After a provider or account switch the lead keeps its tile but runs in a new conversation. The
    /// tile's recorded predecessor (or a Codex-to-Claude origin) proves that this session is the bound lead.
    func rebindHandedOffProjectLead(_ session: WorkspaceSession) async {
        guard let controller = orchestration, let binding = controller.projectLead(for: session.projectID),
              binding.sessionID == session.id, projectLeadSession(binding) == nil,
              CockpitTilePredecessors.showed(session.id, accountID: binding.accountID, threadID: binding.threadID)
              || CockpitProviderOrigins.origin(for: session.id).map({
                  $0.accountID == binding.accountID && $0.threadID == binding.threadID
              }) == true,
              let thread = session.threadID else { return }
        let rebound = ProjectLeadBinding(
            id: binding.id, projectID: binding.projectID, sessionID: session.id, accountID: session.accountID,
            historyAccountID: session.effectiveHistoryAccountID, threadID: thread,
        )
        try? await controller.bindProjectLead(rebound)
    }

    /// `cockpit_session_stop close_tile` locks every tile it closes. For a permanent lead that lock
    /// outlives its reason: 26 closed leads refused every report (31.10.2026, ADR 0055 point 18).
    /// A user's stop and a stopped project keep theirs; releasing starts nothing.
    private func releaseClosedLeadLock(_ lead: WorkspaceSession) {
        let latch = CockpitScopeStopLatch.shared
        guard Self.closedLeadLockExpired(
            origin: latch.state.origins?.sessions[lead.id].flatMap(CockpitStopOrigin.init(rawValue:)),
            locked: latch.isStopped(session: lead.id), tileVisible: workspaceTiles.isVisible(lead.id),
            running: runtimeStore.runtime(for: lead.id)?.lifecycle.isRunning == true,
            globallyStopped: CockpitGlobalStopPolicy.shared.isStopped,
        ), (try? latch.releaseSession(lead.id, project: lead.projectID)) != nil else { return }
        CockpitOrchestrationLog.logger.notice(
            "closed lead \(lead.id.rawValue.uuidString, privacy: .public) released from its close lock",
        )
    }

    static func closedLeadLockExpired(
        origin: CockpitStopOrigin?, locked: Bool, tileVisible: Bool, running: Bool, globallyStopped: Bool,
    ) -> Bool {
        locked && origin == .control && !tileVisible && !running && !globallyStopped
    }

    /// Leads run on the coordinator's provider, model and effort (e.g. Claude Opus 5.5 · medium); under
    /// „Automatisch (Register)“ any Claude model the register may lead on counts as the model (TC#42).
    private func alignProjectLeadRuntime(_ lead: WorkspaceSession) async {
        guard let strategy = orchestration?.state.settings.modelStrategy, let selection = strategy.selection,
              CockpitProjectLeadUpkeepMemory.shouldAlign(lead, tasks: orchestration?.state.tasks ?? [])
        else { return }
        let toClaude = selection.effectiveProvider == .claudeCode
        let registry = CockpitModelRegistry.shared
        let followsRegister = orchestration?.state.settings.followsModelRegister == true
        let underRegister = toClaude && lead.isClaudeSession && followsRegister
        // An unloaded register (first upkeep after a start) cannot judge the lead's model; a later upkeep does.
        if underRegister, registry.registry.models.isEmpty, lead.model != selection.model {
            return
        }
        let keepsModel = underRegister && CockpitLeadRegisterModel.admits(
            lead.model, strategy: strategy, models: registry.registry.models, learning: registry.learning,
        )
        guard lead.isClaudeSession != toClaude || (lead.model != selection.model && !keepsModel)
            || (selection.reasoningEffort.map { $0 != lead.reasoning } ?? false) else { return }
        CockpitProjectLeadUpkeepMemory.aligned.insert(lead.id)
        let changes = BulkRuntimeControlRequest(
            provider: toClaude ? .claude : .codex,
            accountID: toClaude ? nil : orchestration?.state.settings.orchestratorAccountID,
            model: keepsModel ? lead.model : selection.model,
            reasoningEffort: selection.reasoningEffort, recordsManualModelChoice: false,
        )
        let receipts = await switchSessions([lead.id], changes: changes) { _ in }
        if receipts.allSatisfy({ $0.outcome == .cancelled }) {
            CockpitProjectLeadUpkeepMemory.aligned.remove(lead.id)
            return // A known pre-effect deferral remains eligible for the next upkeep.
        }
        if let switched = workspaceSessions.first(where: { $0.id == lead.id }) {
            await rebindHandedOffProjectLead(switched)
        }
    }
}
