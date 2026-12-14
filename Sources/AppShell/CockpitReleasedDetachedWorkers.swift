import CoreDomain
import Darwin
import Foundation
import TerminalAPI
import TerminalHostProtocol
import TerminalSwiftTermAdapter

extension CockpitReleasedWorkers {
    /// A released tile that runs nothing (restore failed, TC#27) while the PTY host holds its CLI: worker
    /// f9aa0962 kept it at candidate 1957 unreleased and without a logged reason (TC#113, 18.11.2026).
    /// A tile without a hosted CLI is history and stays silent (`quiet`).
    enum DetachedVerdict: Equatable { case quiet, hold(String), release }
    /// The launch restore (`CockpitOrphanSweep.restoreSettled`) and a restore or reopen of this tile.
    enum DetachedRestore { case settled, pending, running }

    static let detachedInterval: TimeInterval = 60
    @MainActor static var nextDetachedPass = Date.distantPast
    @MainActor static var hostListUnreadableLogged = false

    static func detachedVerdict(
        _ link: WorkerLink, hosted: Bool, restore: DetachedRestore, tileHold: String?,
        accepted: Bool, leadDecision: String?, lastActivity: Date?, now: Date,
    ) -> DetachedVerdict {
        guard hosted else { return .quiet }
        let reason = restore == .running ? "Wiederherstellung oder Wiederöffnen läuft"
            : restore == .pending ? "Wiederherstellung noch nicht abgeschlossen"
            : tileHold ?? changeRequestHold(link, leadDecision: leadDecision) ?? graceHold(
                link, accepted: accepted, leadDecision: leadDecision, lastActivity: lastActivity, now: now,
            )
        return reason.map { .hold("keine laufende Laufzeit, CLI im PTYHost; \($0)") } ?? .release
    }
}

extension CockpitRootView {
    /// Released after the grace like a running worker, otherwise held with a logged reason; reads the host
    /// list at most once per `detachedInterval`. Returns the number of CLIs ended.
    func stopReleasedDetachedWorkers(_ sessions: [WorkspaceSession], now: Date, budget: Int) async -> Int {
        guard !sessions.isEmpty, now >= CockpitReleasedWorkers.nextDetachedPass,
              let hosted = await hostedReleasedWorkers(sessions), !hosted.isEmpty else { return 0 }
        let decisions = await releasedLeadDecisions(hosted)
        var stopped = 0
        for session in hosted {
            guard let link = CockpitWorkerLinks.shared.links[session.id] else { continue }
            switch detachedReleasedWorkerVerdict(session, link: link, decision: decisions[session.id]) {
            case .quiet:
                continue
            case let .hold(reason):
                CockpitReleasedWorkers.noteHold(session.id, link: link, reason: reason)
            case .release:
                guard stopped < budget else { continue }
                if await stopDetachedReleasedWorker(session, link: link, decision: decisions[session.id]) {
                    stopped += 1
                }
            }
        }
        return stopped
    }

    /// The tiles whose CLI the PTY host holds; nil when its list is unreadable (logged once).
    private func hostedReleasedWorkers(_ sessions: [WorkspaceSession]) async -> [WorkspaceSession]? {
        CockpitReleasedWorkers.nextDetachedPass = Date().addingTimeInterval(CockpitReleasedWorkers.detachedInterval)
        guard let keys = await Self.hostedFrontendKeys() else {
            if !CockpitReleasedWorkers.hostListUnreadableLogged {
                CockpitOrchestrationLog.logger.notice(
                    "released workers without runtime unchecked: host list unreadable",
                )
            }
            CockpitReleasedWorkers.hostListUnreadableLogged = true
            return nil
        }
        CockpitReleasedWorkers.hostListUnreadableLogged = false
        // Only the key the stop addresses, as in the orphan sweep (not a frontend under a former account).
        let hosted = sessions.filter { keys.contains(CockpitPersistentTerminals.retainedFrontendKey(for: $0)) }
        for session in sessions where !hosted.contains(where: { $0.id == session.id }) {
            CockpitReleasedWorkers.loggedHolds[session.id] = nil
        }
        return hosted
    }

    private func detachedReleasedWorkerVerdict(
        _ session: WorkspaceSession, link: WorkerLink, decision: String?, holdingTypingLock: Bool = false,
    ) -> CockpitReleasedWorkers.DetachedVerdict {
        // Read again under the lock: a restore may have started the runtime meanwhile.
        guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true else { return .quiet }
        return CockpitReleasedWorkers.detachedVerdict(
            link, hosted: true,
            restore: CockpitRestoreInFlight.sessions.contains(session.id)
                || CockpitSessionReopenControl.openingTargets[session.id] != nil ? .running
                : CockpitOrphanSweep.restoreSettled ? .settled : .pending,
            tileHold: releasedWorkerHold(session, link: link, holdingTypingLock: holdingTypingLock, detached: true),
            accepted: releasedWorkerAccepted(session, link: link), leadDecision: decision,
            lastActivity: releasedWorkerUserInput(session.id), now: Date(),
        )
    }

    /// Ends the hosted CLI under the typing lock after the link and the verdict are read again.
    private func stopDetachedReleasedWorker(_ session: WorkspaceSession, link: WorkerLink, decision: String?) async
        -> Bool {
        var stopped = false
        do {
            try await CockpitTypingLock.tryRun(session.id) {
                guard let fresh = CockpitWorkerLinks.shared.links[session.id], fresh.delegationID == link.delegationID,
                      detachedReleasedWorkerVerdict(session, link: fresh, decision: decision, holdingTypingLock: true)
                      == .release else { return }
                try await CockpitPersistentTerminals.stopRetainedFrontend(for: session)
                stopped = true
            }
        } catch {
            let hold = "CLI-Stopp fehlgeschlagen: \(error.localizedDescription)"
            CockpitReleasedWorkers.noteHold(session.id, link: link, reason: hold)
            return false
        }
        guard stopped else { return false }
        CockpitReleasedWorkers.loggedHolds[session.id] = nil
        CockpitOrchestrationLog.logger.notice("""
        released worker \(session.id.rawValue.uuidString, privacy: .public) hosted cli stopped (delegation \(
            link.delegationID,
            privacy: .public,
        ), outcome \(link.outcome?.rawValue ?? "-", privacy: .public))
        """)
        return true
    }

    /// Parses a hosted PTY key (`session-<UUID>` or `codex-cli-<AccountUUID>-<SessionUUID>`) into its tile ID.
    nonisolated static func orphanedTileID(forHostedKey key: String) -> SessionID? {
        if key.hasPrefix("session-"), let id = UUID(uuidString: String(key.dropFirst("session-".count))) {
            return SessionID(rawValue: id)
        }
        if key.hasPrefix("codex-cli-") {
            let tail = String(key.dropFirst("codex-cli-".count))
            let parts = tail.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 10, let id = UUID(uuidString: parts.suffix(5).joined(separator: "-")) {
                return SessionID(rawValue: id)
            }
        }
        return nil
    }

    /// Decides whether an unattached hosted frontend is truly orphaned after restore.
    func orphanedRestartFrontendReason(
        forKey key: String, tileID: SessionID, remembered: Set<UUID>, knownTiles: Set<SessionID>,
        sessionsByID: [SessionID: WorkspaceSession],
    ) -> String? {
        guard runtimeStore.runtime(for: tileID)?.lifecycle.isRunning != true,
              !CockpitRestoreInFlight.sessions.contains(tileID),
              CockpitSessionReopenControl.openingTargets[tileID] == nil else { return nil }
        if !knownTiles.contains(tileID) {
            return "orphaned hosted frontend without workspace tile (\(key))"
        }
        guard remembered.contains(tileID.rawValue), let session = sessionsByID[tileID],
              session.restorationFailure == nil, !scopeStopped(session),
              !CockpitManualGoalPauses.holds(session),
              !CockpitResourceComposition.shared.blocksPassiveRestore(session.id) else { return nil }
        return "unattached frontend left detached after restore (\(key))"
    }

    /// Reaps unattached hosted frontends left behind after restore (no tile or failed/skipped restore).
    func sweepOrphanedRestartFrontends(remembered: Set<UUID>) async {
        guard let host = TerminalHostClient.bundled(),
              let inventory = try? await Task.detached(priority: .utility, operation: {
                  try host.sessionsIfPresent() ?? []
              }).value else { return }
        let knownTiles = Set(allWorkspaceSessions.map(\.id))
        let sessionsByID = Dictionary(workspaceSessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in inventory where !entry.attached {
            guard let tileID = Self.orphanedTileID(forHostedKey: entry.key),
                  let reason = orphanedRestartFrontendReason(
                      forKey: entry.key, tileID: tileID, remembered: remembered,
                      knownTiles: knownTiles, sessionsByID: sessionsByID,
                  ),
                  runtimeStore.runtime(for: tileID)?.lifecycle.isRunning != true else { continue }
            let logLine = "restore of \(tileID.rawValue.uuidString) failed, recovery none, reason \(reason)"
            CockpitOrchestrationLog.logger.error("\(logLine, privacy: .public)")
            if let identity = TerminalProcessIdentity.capture(entry.processIdentifier) {
                await Task.detached(priority: .utility, operation: { [self] in
                    guard TerminalProcessIdentity.capture(entry.processIdentifier) == identity else { return }
                    let stillOrphaned = await MainActor.run {
                        runtimeStore.runtime(for: tileID)?.lifecycle.isRunning != true
                            && !CockpitRestoreInFlight.sessions.contains(tileID)
                            && CockpitSessionReopenControl.openingTargets[tileID] == nil
                    }
                    guard stillOrphaned else { return }
                    _ = try? host.signal(key: entry.key, SIGTERM, process: entry.processIdentifier)
                }).value
            }
        }
    }
}
