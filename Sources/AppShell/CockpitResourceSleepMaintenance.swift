import CoreDomain
import Foundation
import SessionFeature
import TerminalSwiftTermAdapter

extension CockpitRootView {
    /// The existing inactivity maintenance slot owns timing. Up to `CockpitResourceSleepBatch.limit`
    /// sleeps or completion probes per pass bound each batch: one per pass left 40 idle tiles awake for
    /// hours on a loaded Mac, whose passes ran every 70–150 s (22.11.2026).
    func maintainResourceSleep() async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return }
        // Counted even with automatic sleep off: the settings row and the toolbar show it either way.
        CockpitAgentProcessCeiling.shared.observe(running: runningAgentCount())
        guard UserDefaults.cockpit.object(forKey: CockpitInactiveSessionDeactivator.enabledKey) as? Bool ?? true
        else { return }
        let resources = CockpitResourceComposition.shared
        await resources.refreshHostResources()
        let statuses = resourceSleepStatuses()
        CockpitResourceSleepBatch.retain(Set(workspaceSessions.map(\.id)))
        CockpitSleepInputRead.retain(Set(workspaceSessions.map(\.id)))
        let (candidates, activity) = Self.resourceSleepCandidates(workspaceSessions, eligible: {
            !resources.blocksPassiveRestore($0.id) && workspaceTiles.isVisible($0.id)
                && runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true
                && CockpitInactiveSessionDeactivator.isQuiet(statuses[$0.id] ?? .checking)
        }, protection: { session in
            let read = sleepProtection(session)
            CockpitResourceSleepBatch.noteBlockers(
                session.id, read.blockers, reason: CockpitSleepInputRead.reason(session.id),
            )
            return read
        })
        let completed = Dictionary(uniqueKeysWithValues: candidates.compactMap { session in
            Self.restAnchor(resources.sleeps[session.id], for: session).map { (session.id, $0) }
        })
        let due = CockpitInactiveSessionDeactivator.shared.due(
            Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, statuses[$0.id] ?? .checking) }),
            confirmedIdle: Set(completed.keys), lastActivity: activity, selected: nil, completedAt: completed,
            // Lead and ceiling rest intervals; the same choice the sleep's effect boundary applies.
            quietPeriods: Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, sleepQuietPeriod(for: $0)) }),
        )
        await sleepResourceBatch(candidates, due: due, anchored: Set(completed.keys))
    }

    private func sleepResourceBatch(
        _ candidates: [WorkspaceSession],
        due: Set<SessionID>,
        anchored: Set<SessionID>,
    ) async {
        let resources = CockpitResourceComposition.shared
        var handled = Set<SessionID>()
        let ceiling = CockpitAgentProcessCeiling.shared
        for _ in 0 ..< CockpitResourceSleepBatch.limit(running: ceiling.running, ceiling: ceiling.limit) {
            // Read per step: the sleep before refreshed the host sample and may have ended the pressure.
            let pressure = resources.hasMemoryPressure
            guard let step = Self.resourceSleepStep(
                candidates.map(\.id).filter { !handled.contains($0) }, due: due, anchored: anchored,
                pressure: pressure, lastProbe: resources.lastSleepProbe,
            ), let session = candidates.first(where: { $0.id == step.session }) else { return }
            handled.insert(session.id)
            resources.lastSleepProbe[session.id] = Date()
            if step.sleeps {
                _ = await sleepSessionForResources(session, reason: pressure ? .memoryPressure : .inactivity)
                await resources.refreshHostResources()
            } else {
                // Establish a real completed-turn anchor once, before starting its rest interval.
                // A repaint never rewrites it. Fresh signal checks still run again at the effect boundary.
                await probeResourceCompletion(session)
            }
        }
    }

    /// The eligible sessions without a sleep blocker and their last activity, from one protection read per
    /// session (TC#81 E5e): the blocker filter and the activity map each read the tile's screen before.
    /// Synchronous, so both see the same state; the sleep's effect boundary checks afresh.
    static func resourceSleepCandidates(
        _ sessions: [WorkspaceSession], eligible: (WorkspaceSession) -> Bool,
        protection: (WorkspaceSession) -> SessionSleepLocalProtection,
    ) -> (candidates: [WorkspaceSession], activity: [SessionID: Date]) {
        var candidates: [WorkspaceSession] = []
        var activity: [SessionID: Date] = [:]
        for session in sessions where eligible(session) {
            let read = protection(session)
            guard read.blockers.isEmpty else { continue }
            candidates.append(session)
            activity[session.id] = read.lastActivityAt
        }
        return (candidates, activity)
    }

    /// A lead that only waits (poll loop, workers that report on their own) rests.
    private func resourceSleepStatuses() -> [SessionID: SessionStatus] {
        let facts = sessionPresentationFacts()
        return Dictionary(uniqueKeysWithValues: workspaceSessions.map { session in
            (session.id, leadRestStatus(
                session, status: facts.statuses[session.id] ?? .checking, signals: facts.signals[session.id],
            ))
        })
    }

    /// Sleeps and completion probes share one rotation: a due session its effect boundary keeps
    /// refusing must not starve every other session of the anchor that starts its rest interval.
    static func resourceSleepStep(
        _ candidates: [SessionID], due: Set<SessionID>, anchored: Set<SessionID>, pressure: Bool,
        lastProbe: [SessionID: Date],
    ) -> (session: SessionID, sleeps: Bool)? {
        candidates.filter { pressure || due.contains($0) || !anchored.contains($0) }
            .min { (lastProbe[$0] ?? .distantPast) < (lastProbe[$1] ?? .distantPast) }
            .map { ($0, pressure || due.contains($0)) }
    }

    /// A completion recorded under another provider or binding is not this session's rest anchor.
    static func restAnchor(_ record: SessionSleepRecord?, for session: WorkspaceSession) -> Date? {
        guard let record, let reference = session.persistedReference,
              record.anchor.matches(reference, provider: session.isClaudeSession ? "claude" : "codex")
        else { return nil }
        return record.anchor.completedAt
    }

    private func probeResourceCompletion(_ session: WorkspaceSession) async {
        do {
            if session.isClaudeSession {
                let anchor = try await claudeSleepAnchor(session)
                let local = sleepProtection(session)
                // A manual sleep may have begun during the native reads; never reopen it as awake.
                guard local.isComplete, local.blockers.isEmpty,
                      !CockpitResourceComposition.shared.blocksPassiveRestore(session.id) else {
                    let reason = [CockpitSleepInputRead.reason(session.id), sleepIncompleteCause]
                        .compactMap(\.self).joined(separator: "; ")
                    return CockpitResourceSleepBatch.noteBlockers(
                        session.id, local.isComplete ? local.blockers : local.blockers.union([.unknown]),
                        reason: reason.isEmpty ? nil : reason,
                    )
                }
                try await CockpitResourceComposition.shared.persistSleep(.init(
                    anchor: anchor,
                    reason: .inactivity,
                    phase: .awake,
                ))
            } else {
                let evidence = try await codexSleepEvidence(session)
                try await rememberSleepCompletion(evidence, session: session)
            }
        } catch {
            // Incomplete native evidence protects this session; the cause stays readable in the log.
            CockpitResourceSleepLog.failure(session.id, stage: "probe", error)
        }
    }
}

extension CockpitRootView {
    /// Unknown sleep records settle against the real tile on every maintenance pass, including the
    /// first after launch: a running frontend (tile runtime or a live PTY-host process of this tile)
    /// is awake, none at all is a stranded sleep the next input or resume restores. Before this, an
    /// unconfirmed frontend stop left the record unknown for good and every note waited for it.
    /// Sleep and resume transactions hold the typing lock; a held lock skips the session this pass.
    func settleUnknownSleeps() async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return }
        await finishSleepSwitchesAway()
        let resources = CockpitResourceComposition.shared
        let unknown = workspaceSessions.filter { resources.sleeps[$0.id]?.phase == .unknown }
        // An unreadable host list proves nothing either way; the next pass asks again.
        guard !unknown.isEmpty, let hosted = await Self.hostedFrontendKeys() else { return }
        for session in unknown {
            _ = try? await CockpitTypingLock.tryRun(session.id) {
                guard let record = resources.sleeps[session.id], !resources.isResuming(session.id),
                      !CockpitRestoreInFlight.sessions.contains(session.id) else { return }
                let running = runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
                    || Self.hostsFrontend(hosted, of: session)
                guard let settled = record.settled(frontendRunning: running) else { return }
                try await resources.persistSleep(settled)
                let line = "sleep settled \(session.id.rawValue.uuidString) "
                    + "\(record.diagnostic ?? "-") -> \(running ? "awake" : "stranded")"
                CockpitResourceSleepLog.logger.notice("\(line, privacy: .public)")
            }
        }
    }

    /// Keys of the PTY host's running processes; empty only when discovery proved no host exists,
    /// nil when a host may exist but its list is unreadable. Never launches a host.
    nonisolated static func hostedFrontendKeys() async -> Set<String>? {
        guard let client = TerminalHostClient.bundled() else { return [] }
        return await Task.detached(priority: .utility) { () -> Set<String>? in
            // `try?` would flatten "no host" into "unreadable"; both answers matter here.
            do { return try Set((client.sessionsIfPresent() ?? []).map(\.key)) } catch { return nil }
        }.value
    }

    /// The host keys `CockpitPersistentTerminals.stopRetainedFrontend` addresses for this tile.
    static func hostsFrontend(_ keys: Set<String>, of session: WorkspaceSession) -> Bool {
        let id = session.id.rawValue.uuidString
        return keys.contains("session-" + id)
            || keys.contains { $0.hasPrefix("codex-cli-") && $0.hasSuffix("-" + id) }
    }
}
