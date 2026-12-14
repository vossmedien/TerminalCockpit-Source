import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    /// A stopped tile without open work takes the new binding without a start and without a handover
    /// turn (TC#152: "alle" woke 317 tiles, each with a turn). Before, only a finished tile changing
    /// provider did (31.10.2026, BFBF29; 1.11.2026, C3D64E). A tile with open work, and a bound lead
    /// whose conversation would not survive, keeps the live switch; `BulkRuntimeHandoffScope` decides.
    func stoppedTileTakesBindingOnly(_ id: SessionID, changes: BulkRuntimeControlRequest) async -> Bool {
        guard runtimeStore.runtime(for: id)?.lifecycle.isRunning != true, !changes.changesPermissions,
              let source = try? bulkRuntimeSource(id, changes: changes) else { return false }
        let request = runtimeSwitchRequest(for: source)
        guard let target = try? changes.target(
            from: request.runtimeTarget, resolver: runtimeControlResolver, origin: request.originAccountID,
        ) else { return false }
        var facts = bulkHandoffFacts(source, current: request.runtimeTarget, target: target)
        guard BulkRuntimeHandoffScope.takesBindingOnly(facts) else { return false }
        // The slower reads only for a tile that is otherwise without open work.
        facts.goal = await bulkHandoffGoal(source)
        facts.worktreeChanged = await bulkHandoffWorktreeChanged(source)
        return BulkRuntimeHandoffScope.takesBindingOnly(facts)
    }

    /// Explicit batches may configure an ended Codex original without starting its exhausted account.
    /// Provider handoffs still wake and verify their original before entering the existing switch,
    /// unless the original leaves a reserve-blocked account.
    func withBulkRuntimeAwake(
        _ id: SessionID, changes: BulkRuntimeControlRequest, bindingOnly: Bool = false,
        apply: () async throws -> BulkRuntimeControlReceipt,
    ) async throws -> BulkRuntimeControlReceipt {
        let resources = CockpitResourceComposition.shared
        // A closed tile has no process to wake: its binding is saved without any start.
        guard bulkRuntimeSessions.contains(where: { $0.id == id }),
              resources.manualStarts.contains(id), let record = resources.sleeps[id],
              record.blocksPassiveRestore else {
            return try await apply()
        }
        let source = try bulkRuntimeSource(id, changes: changes)
        let request = runtimeSwitchRequest(for: source)
        let target = try changes.target(
            from: request.runtimeTarget, resolver: runtimeControlResolver, origin: request.originAccountID,
        )
        return try await withBulkRuntimeAwake(
            source, record: record, current: request.runtimeTarget, target: target, changes: changes,
            bindingOnly: bindingOnly, apply: apply,
        )
    }

    func withBulkRuntimeAwake(
        _ source: WorkspaceSession, record: SessionSleepRecord, current: SessionRuntimeTarget,
        target: SessionRuntimeTarget, changes: BulkRuntimeControlRequest, bindingOnly: Bool = false,
        apply: () async throws -> BulkRuntimeControlReceipt,
    ) async throws -> BulkRuntimeControlReceipt {
        let resources = CockpitResourceComposition.shared
        guard RuntimeSwitchKind(from: current, to: target) != .none || changes.changesPermissions
        else { return try await apply() }
        let canRebind = target.provider == .codex && !changes.changesPermissions
            && source.persistedReference.map { record.anchor.matches($0, provider: "codex") } == true
            && CockpitSleepRebind.admits(
                record, unreadable: resources.unreadableSleepIDs.contains(source.id),
                isClaude: source.isClaudeSession,
            )
        if canRebind {
            return try await configureBulkSleepingOriginal(source, target: target, apply: apply)
        }
        let provider = source.isClaudeSession ? "claude" : "codex"
        let anchored = source.persistedReference.map { record.anchor.matches($0, provider: provider) } == true
        if Self.leavesBlockedAccountAsleep(
            record, unreadable: resources.unreadableSleepIDs.contains(source.id),
            anchored: anchored,
            current: current, target: target,
            sourceBlocked: CockpitAccountWorkReserve.shared.blocked[source.accountID] != nil,
            changesPermissions: changes.changesPermissions,
        ) {
            return try await switchBulkSleepingOriginalAway(source, record: record, apply: apply)
        }
        // The blocked-account handoff above keeps the record on purpose; every other provider switch
        // cannot resume the old provider's sleep (its anchor is provider- and thread-bound) and must
        // not wake the tile just to fail on the target's quota (31.10.2026: the leads hung the app).
        // Only a record anchored to this tile's current binding may be ended here; a stale one keeps
        // the existing refusal. A tile without open work never wakes for a handover (TC#152).
        if anchored, Self.endsSleepForProviderSwitch(
            current: current, target: target,
            running: runtimeStore.runtime(for: source.id)?.lifecycle.isRunning == true,
            // A held backend stays where it is: such a tile wakes and takes the live switch as before.
            bindingOnly: bindingOnly && record.backend == .ended && record.isResumable,
        ) {
            try resources.endSleep(record)
            return try await apply()
        }
        // A tile at a removed Claude account cannot wake there (TC#102): a switch to another account
        // ends its sleep and starts on the target only.
        if anchored, target.accountID != current.accountID, ClaudeRetiredAccounts.contains(source.accountID) {
            try resources.endSleep(record)
            return try await apply()
        }
        try await resumeResourceSession(source, focusAfterRestore: false)
        return try await apply()
    }

    /// A provider switch cannot resume the old provider's sleep: its anchor names the old provider
    /// and thread. A running tile switches through its process; a sleeping or closed one keeps its
    /// binding without a wake, so a target that cannot start never blocks the caller. A tile without
    /// open work (`bindingOnly`) takes any account change the same way.
    nonisolated static func endsSleepForProviderSwitch(
        current: SessionRuntimeTarget, target: SessionRuntimeTarget, running: Bool, bindingOnly: Bool = false,
    ) -> Bool {
        !running && (bindingOnly || target.provider != current.provider)
    }

    /// A switch to another account is the way out of the source's work reserve: waking the ended
    /// original there would only meet that reserve (25.10.2026, build 1673: 0/1). Only the target's
    /// own checks may refuse; a model or permission change on the blocked account still wakes there.
    nonisolated static func leavesBlockedAccountAsleep(
        _ record: SessionSleepRecord, unreadable: Bool, anchored: Bool, current: SessionRuntimeTarget,
        target: SessionRuntimeTarget, sourceBlocked: Bool, changesPermissions: Bool,
    ) -> Bool {
        sourceBlocked && !unreadable && anchored && !changesPermissions && target.accountID != current.accountID
            && record.phase == .sleeping && record.isResumable && record.backend == .ended
    }

    /// The existing switch runs under the sleep: only it may switch and start the target. Once the tile
    /// runs on another account its sleep is over; an original still on its account stays asleep, even
    /// when the switch moved it to another folder before it failed. A durable marker names the source
    /// in between: an interruption, a crash or a failed write is settled on the next maintenance pass.
    private func switchBulkSleepingOriginalAway(
        _ source: WorkspaceSession, record: SessionSleepRecord,
        apply: () async throws -> BulkRuntimeControlReceipt,
    ) async throws -> BulkRuntimeControlReceipt {
        let resources = CockpitResourceComposition.shared
        guard CockpitSleepRebind.inFlight.insert(source.id).inserted else {
            throw CockpitResourceControlError.bindingChanged
        }
        defer { CockpitSleepRebind.inFlight.remove(source.id) }
        CockpitSleepSwitchAway.setPending(source.id, source: source.accountID)
        let receipt = try await resources.withExplicitResume(record) { try await apply() }
        guard let current = workspaceSessions.first(where: { $0.id == source.id }) else { return receipt }
        guard current.accountID != source.accountID else {
            CockpitSleepSwitchAway.setPending(source.id, source: nil)
            return receipt
        }
        guard await finishSleepSwitchAway(current, record: record) else {
            return .init(subject: .session(source.id), outcome: .unconfirmed("Schlafbindung nicht bestätigt."))
        }
        return receipt
    }

    /// Settles every switch away a crash or an interruption left between the tile's new binding and
    /// its awake sleep record. A switch still running owns its own marker, and a quota rebind to the
    /// tile's current account owns the record; its wake finishes it. A record only our own failed
    /// write marked unreadable is still the one in memory and is written again; one that could not
    /// be loaded stays protected with its marker.
    func finishSleepSwitchesAway() async {
        let resources = CockpitResourceComposition.shared
        for key in CockpitSleepSwitchAway.pending().keys {
            guard let session = workspaceSessions.first(where: { $0.id.rawValue.uuidString == key }) else {
                // A closed tile has no sleep left to end.
                CockpitSleepSwitchAway.clear(key)
                continue
            }
            guard !CockpitSleepRebind.inFlight.contains(session.id),
                  CockpitSleepRebind.pending()[key] != session.accountID.rawValue.uuidString,
                  resources.sleeps[session.id] != nil || !resources.unreadableSleepIDs.contains(session.id)
            else { continue }
            guard let record = resources.sleeps[session.id],
                  CockpitSleepSwitchAway.pending()[key] == record.anchor.reference.accountID.rawValue.uuidString,
                  session.accountID != record.anchor.reference.accountID else {
                // The switch never took effect, or another sleep replaced this one: nothing to end.
                CockpitSleepSwitchAway.setPending(session.id, source: nil)
                continue
            }
            _ = await finishSleepSwitchAway(session, record: record)
        }
    }

    /// The tile runs on another account: the source's sleep is over. A failed write keeps the marker
    /// for the next pass; the record stays protected meanwhile, never resumed on the old binding.
    private func finishSleepSwitchAway(_ session: WorkspaceSession, record: SessionSleepRecord) async -> Bool {
        do {
            if record.phase != .awake {
                try await CockpitResourceComposition.shared.persistSleep(
                    .init(anchor: record.anchor, reason: record.reason, phase: .awake),
                )
            }
            CockpitSleepSwitchAway.setPending(session.id, source: nil)
            return true
        } catch {
            CockpitResourceSleepLog.failure(session.id, stage: "sleep-switch-away", error)
            return false
        }
    }

    private func configureBulkSleepingOriginal(
        _ source: WorkspaceSession, target: SessionRuntimeTarget,
        apply: () async throws -> BulkRuntimeControlReceipt,
    ) async throws -> BulkRuntimeControlReceipt {
        guard !CockpitSleepRebind.inFlight.contains(source.id) else {
            throw CockpitResourceControlError.bindingChanged
        }
        CockpitSleepRebind.inFlight.insert(source.id)
        CockpitSleepRebind.setPending(source.id, target: target.accountID)
        defer { CockpitSleepRebind.inFlight.remove(source.id) }
        do {
            let receipt = try await apply()
            guard let current = workspaceSessions.first(where: { $0.id == source.id }) else { return receipt }
            if RuntimeSwitchSourceBinding(current) == RuntimeSwitchSourceBinding(source) {
                CockpitSleepRebind.setPending(source.id, target: nil)
                return receipt
            }
            guard await finishSleepRebind(current) else {
                return .init(subject: .session(source.id), outcome: .unconfirmed("Schlafbindung nicht bestätigt."))
            }
            return receipt
        } catch {
            if workspaceSessions.contains(where: {
                $0.id == source.id && RuntimeSwitchSourceBinding($0) == RuntimeSwitchSourceBinding(source)
            }) {
                CockpitSleepRebind.setPending(source.id, target: nil)
            }
            throw error
        }
    }
}

/// Sessions whose switch away from a reserve-blocked account runs under their sleep, by source
/// account. It survives a crash between the tile's new binding and its awake sleep record.
@MainActor
enum CockpitSleepSwitchAway {
    static let pendingKey = "cockpit.sleep-switch-away.pending"

    static func pending(_ defaults: UserDefaults = .cockpit) -> [String: String] {
        defaults.dictionary(forKey: pendingKey) as? [String: String] ?? [:]
    }

    static func setPending(_ id: SessionID, source: AccountID?, _ defaults: UserDefaults = .cockpit) {
        var entries = pending(defaults)
        entries[id.rawValue.uuidString] = source?.rawValue.uuidString
        defaults.set(entries, forKey: pendingKey)
    }

    static func clear(_ key: String, _ defaults: UserDefaults = .cockpit) {
        var entries = pending(defaults)
        entries[key] = nil
        defaults.set(entries, forKey: pendingKey)
    }
}
