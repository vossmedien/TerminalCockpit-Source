import CoreDomain
import Foundation
import OpenCodeAdapter
import OrchestrationFeature

extension CockpitRootView {
    func repairColdProjectLead(_ binding: ProjectLeadBinding, lead: WorkspaceSession, requestID: UUID) async throws
        -> String {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try await CockpitTypingLock.tryRunForExplicitRestore(lead.id, project: lead.projectID) {
            try requireColdProjectLead(binding, lead: lead, permit: permit)
            guard await ProjectReachability.existingPaths([lead.path]).contains(lead.path) else {
                throw ProjectLeadBindingError.invalid
            }
            // A hidden retained TUI can still hold the old socket. Verify its original
            // account/session/thread/CWD and exclusive detachment before this explicit stop.
            let retained = try await CockpitPersistentTerminals.retainedReattachment(
                for: lead, workingDirectory: SessionWorkingDirectoryPath.canonicalURL(lead.path),
            )
            try requireColdProjectLead(binding, lead: lead, permit: permit)
            if let retained {
                guard retained.kind == .managedRemote else { throw ProjectLeadBindingError.invalid }
                try await stopSessionFrontend(lead)
            }
            try requireColdProjectLead(binding, lead: lead, permit: permit)
            try await endSessionServerIfPresent(lead)
            try requireColdProjectLead(binding, lead: lead, permit: permit)
        }
        try requireColdProjectLead(binding, lead: lead, permit: permit)
        return try await reopenProjectLead(binding, requestID: requestID)
    }

    private func requireColdProjectLead(
        _ binding: ProjectLeadBinding, lead: WorkspaceSession, permit: CockpitGlobalStopPermit,
    ) throws {
        try Task.checkCancellation()
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        guard !lead.isClaudeSession, validProjectLeadChat(binding),
              let current = projectLeadSession(binding),
              CockpitSessionReopenControl.sameBinding(lead, current), !scopeStopped(current),
              !CockpitRestoreInFlight.sessions.contains(lead.id),
              CockpitSessionReopenControl.openingTargets[lead.id] == nil,
              runtimeStore.runtime(for: lead.id)?.lifecycle.isRunning != true else {
            throw ProjectLeadBindingError.invalid
        }
    }

    func stopSessionFrontend(_ session: WorkspaceSession) async throws {
        // An OpenCode tile's turn runs on its own server, which survives the TUI. Stop the turn first,
        // so a stop really ends the work instead of leaving it running unseen (SPAR-AC-12, open
        // question 1). Bounded and best effort: the frontend still stops when the server cannot
        // answer, and the stop's own result is reported as before.
        if session.isOpenCodeSession, let thread = session.threadID {
            await interruptOpenCodeTurn(session, thread: thread, home: openCodeHomeOverride, account: session.accountID)
        }
        if let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning {
            try await runtime.lifecycle.stop()
        }
        // This read-only discovery also covers deferred/minimized tiles, even when the
        // setting changed since launch. It cannot materialize or restart an absent process.
        try await CockpitPersistentTerminals.stopRetainedFrontend(for: session)
        // A tile this run never attached reads "not connected" from the host's inventory (TC#66).
        CockpitWriterClaimObservation.refreshHostKeys(force: true)
        // A stopped or closed tile takes its own OpenCode service with it (review 8, point 5).
        if session.isOpenCodeSession {
            _ = await OpenCodeSessionSupport.stopTileService(
                tile: session.id, model: session.model, account: session.accountID,
            )
        }
    }

    /// Interrupts the tile's turn on its own OpenCode server, with the tile's own environment and
    /// account; account B never interrupts through another profile.
    func interruptOpenCodeTurn(
        _ session: WorkspaceSession, thread: String, home: URL? = nil, account: AccountID,
    ) async {
        guard let lookup = try? await OpenCodeSessionSupport.tileConfiguration(
            tile: session.id, model: session.model, directory: URL(fileURLWithPath: session.path),
            environment: OpenCodeTileLookupSeam.environment, home: home, account: account,
        ) else { return }
        // `opencode api` boots a server when the tile's own one has ended, and every boot restarts the
        // turns of all tiles on the account's database (F2, 17.11.2026). No service, no turn to end.
        let stopped = await readOpenCodeStore(lookup, priority: .userInitiated) { lookup in
            OpenCodeSessionInterrupt.stop(
                sessionID: thread, executable: lookup.executable, environment: lookup.environment,
                directory: lookup.workingDirectory,
            )
        } ?? false
        CockpitOrchestrationLog.logger.notice(
            "opencode turn \(thread, privacy: .public) interrupted: \(stopped, privacy: .public)",
        )
    }

    func endSessionServerIfPresent(_ session: WorkspaceSession) async throws {
        guard !session.isClaudeSession, !session.isOpenCodeSession, !session.isAntigravitySession else { return }
        if let closing = orchestrationConnector as? any OrchestrationSessionTerminating {
            // A retained backend may exist even before this tile reconnects after app startup.
            // The runtime validates the private native receipt; this never starts a server.
            try await SessionServerCloseRetry.run {
                try await closing.close(session)
            }
            CockpitPersistentTerminals.forgetConnection(for: session)
        } else if CockpitPersistentTerminals.hasSessionServer(for: session) {
            throw OrchestrationError.unavailable
        }
    }
}

/// A just-terminated session server can fail its first stop verification (descendants still
/// exiting, a lagging host PID). `closeSession` keeps its owner for a retry, but tile actions used to
/// show that first miss as "nicht verbunden" although the server was gone. Ceiling: three attempts within
/// about three seconds; a server that is still not provably stopped stays a visible error.
@MainActor
enum SessionServerCloseRetry {
    static func run(
        attempts: Int = 3, delay: Duration = .seconds(1), _ close: () async throws -> Void,
    ) async throws {
        for attempt in 1 ... max(attempts, 1) {
            do {
                try await close()
                return
            } catch let error as OrchestrationError where error == .unavailable && attempt < attempts {
                try await Task.sleep(for: delay * attempt)
            }
        }
    }
}

extension OrchestrationSessionTerminating {
    /// Closes the tile's native session with the storage its history lives in.
    func close(_ session: WorkspaceSession) async throws {
        try await closeSession(
            accountID: session.accountID, sessionID: session.id, historyAccountID: session.effectiveHistoryAccountID,
        )
    }
}
