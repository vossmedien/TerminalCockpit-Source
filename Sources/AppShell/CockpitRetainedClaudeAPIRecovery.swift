import CoreDomain
import Foundation
import TerminalAPI
import TerminalSwiftTermAdapter

/// Read-only discovery. Neither a missing host nor missing provenance authorizes a new console.
enum CockpitRetainedClaudeAPIRecovery {
    struct Snapshot: Sendable {
        let identity: TerminalProcessIdentity
        let workingDirectory: String
        let arguments: [String]

        var birth: Date {
            Date(timeIntervalSince1970: Double(identity.seconds) + Double(identity.microseconds) / 1_000_000)
        }
    }

    static func snapshot(key: String) throws -> Snapshot? {
        guard let host = TerminalHostClient.bundled(), let inventory = try host.sessionsIfPresent() else { return nil }
        let matches = inventory.filter { $0.key == key }
        guard !matches.isEmpty else { return nil }
        guard matches.count == 1, let entry = matches.first,
              let identity = TerminalProcessIdentity.capture(entry.processIdentifier),
              let directory = RetainedTerminalProcessInspection.workingDirectory(of: entry.processIdentifier),
              let arguments = RetainedTerminalProcessInspection.arguments(of: entry.processIdentifier),
              TerminalProcessIdentity.capture(entry.processIdentifier) == identity else {
            throw HostClientError.rejected("retained API process identity is unavailable")
        }
        return Snapshot(identity: identity, workingDirectory: directory, arguments: arguments)
    }

    @MainActor
    static func configuration(
        for session: WorkspaceSession, snapshot: Snapshot, accounts: ClaudeAccountsController = .shared,
    ) throws -> TerminalLaunchConfiguration {
        let expected = try requireOriginalRuntime(session, snapshot: snapshot, accounts: accounts)
        // The placeholder never runs: the adapter must reopen and verify this existing process.
        return TerminalLaunchConfiguration(
            executable: URL(fileURLWithPath: "/usr/bin/true"),
            workingDirectory: SessionWorkingDirectoryPath.canonicalURL(session.path),
            inheritsEnvironment: false,
        ).persisting(TerminalPersistence(
            key: key(for: session), creationPolicy: .requireExistingProcess, retainedProcess: expected,
        ))
    }

    @MainActor
    @discardableResult
    static func requireOriginalRuntime(
        _ session: WorkspaceSession, snapshot: Snapshot, accounts: ClaudeAccountsController = .shared,
    ) throws -> RetainedTerminalProcess {
        guard accounts.account(session.accountID)?.isAPI == true, let thread = session.threadID,
              snapshot.workingDirectory == SessionWorkingDirectoryPath.canonicalURL(session.path).path,
              CockpitSessionReopenControl.matchesOriginalClaudeRuntime(
                  session, arguments: snapshot.arguments, process: snapshot.identity.processIdentifier,
                  birth: snapshot.birth, accounts: accounts,
              ) else {
            throw HostClientError.rejected("retained API console does not match its saved account and conversation")
        }
        let expected = RetainedTerminalProcess(
            identity: snapshot.identity, workingDirectory: snapshot.workingDirectory,
            resumedThreadID: thread, accountID: session.accountID.rawValue.uuidString,
            provenance: .claudeAPI(arguments: snapshot.arguments),
        )
        guard RetainedTerminalProcessInspection.matches(expected) else {
            throw HostClientError.rejected("retained API process identity changed")
        }
        return expected
    }

    static func key(for session: WorkspaceSession) -> String {
        "session-\(session.id.rawValue.uuidString)"
    }
}

extension CockpitRootView {
    /// Shares the existing pre/post-await restore authorization without growing the launch branch.
    func authorizedClaudeRestore(
        _ session: WorkspaceSession, stillWanted: (@MainActor (WorkspaceSession) -> Bool)?,
        launch: (@MainActor @Sendable () async throws -> Void)?,
    ) async throws -> @MainActor @Sendable () async throws -> Void {
        let permit = try scopeWorkPermit(session.id, session.projectID)
        let authorize: @MainActor @Sendable () async throws -> Void = {
            try requireClaudeRestoreWork(session, permit: permit, stillWanted: stillWanted)
            try await launch?()
            try requireClaudeRestoreWork(session, permit: permit, stillWanted: stillWanted)
        }
        try await authorize()
        return authorize
    }

    func restoreRetainedClaudeAPISessions(permit: CockpitGlobalStopPermit) async {
        let sessions = workspaceSessions.filter { ClaudeAccountsController.shared.account($0.accountID)?.isAPI == true }
        for session in sessions {
            guard CockpitGlobalStopPolicy.shared.isCurrent(permit), retainedClaudeAPISourceIsCurrent(session),
                  runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true else { continue }
            await restore(
                session, focusAfterRestore: false,
                reviewedPermissions: requiresImportedSessionReview(session) ? session.permissions : nil,
                recordsManualOpen: false,
                stillWanted: { candidate in
                    CockpitGlobalStopPolicy.shared.isCurrent(permit)
                        && candidate.id == session.id && retainedClaudeAPISourceIsCurrent(session)
                },
                continuesRestoredWork: false, existingRetainedOnly: true,
            )
        }
    }

    private func retainedClaudeAPISourceIsCurrent(_ session: WorkspaceSession) -> Bool {
        let source = RuntimeSwitchSourceBinding(session)
        return !Task.isCancelled && !CockpitRunningSessionMemory.isTerminating
            && !scopeStopped(session) && !CockpitManualGoalPauses.holds(session)
            && CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil
            && ClaudeAccountsController.shared.account(session.accountID)?.isAPI == true
            && workspaceSessions.contains {
                $0.projectID == session.projectID && RuntimeSwitchSourceBinding($0) == source
                    && $0.computerUsePolicy == session.computerUsePolicy && $0.instructions == session.instructions
            }
    }

    func restoreRetainedClaudeAPI(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)?,
        replacementReceipt: WorkspaceSessionReplacementReceipt?,
        authorize: @escaping @MainActor @Sendable () async throws -> Void,
    ) async throws -> WorkspaceRestoreOutcome {
        let accounts = ClaudeAccountsController.shared
        guard let account = accounts.account(session.accountID), account.isAPI else { return .skipped }
        let current: @MainActor @Sendable (WorkspaceSession) -> Bool = { _ in
            retainedClaudeAPISourceIsCurrent(session) && accounts.account(session.accountID) == account
                && runtimeStore.runtime(for: session.id) === runtime
                && runtime.accountID == session.accountID && runtime.threadID == session.threadID
                && (stillWanted?(session) ?? true)
        }
        let requireCurrent: @MainActor @Sendable () async throws -> Void = {
            guard current(session) else { throw CancellationError() }
            try await authorize()
            guard current(session) else { throw CancellationError() }
        }
        try await requireCurrent()
        let key = CockpitRetainedClaudeAPIRecovery.key(for: session)
        let snapshot = try await Task.detached(priority: .utility) {
            try CockpitRetainedClaudeAPIRecovery.snapshot(key: key)
        }.value
        try await requireCurrent()
        guard let snapshot else { return .skipped }
        let configuration = try CockpitRetainedClaudeAPIRecovery.configuration(for: session, snapshot: snapshot)
        let validate: @MainActor @Sendable () async throws -> Void = {
            try await requireCurrent()
            try CockpitRetainedClaudeAPIRecovery.requireOriginalRuntime(session, snapshot: snapshot)
        }
        return try await adoptRetainedClaudeAPI(
            session, runtime: runtime, configuration: configuration, stillWanted: current,
            replacementReceipt: replacementReceipt, authorize: validate,
        )
    }

    private func adoptRetainedClaudeAPI(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime, configuration: TerminalLaunchConfiguration,
        stillWanted: @escaping @MainActor @Sendable (WorkspaceSession) -> Bool,
        replacementReceipt: WorkspaceSessionReplacementReceipt?,
        authorize: @escaping @MainActor @Sendable () async throws -> Void,
    ) async throws -> WorkspaceRestoreOutcome {
        try await authorize()
        let restored = session.restoredClaudeSession()
        try await startRestoredClaudeRuntime(
            restored, runtime: runtime, configuration: configuration, stillWanted: stillWanted,
            replacementReceipt: replacementReceipt, authorize: authorize,
        )
        try await authorize()
        guard runtime.lifecycle.didReattach,
              runtime.lifecycle.existingProcessIdentity == configuration.persistence?.retainedProcess?.identity
        else { throw HostClientError.rejected("retained API attachment was not confirmed") }
        await handleRestorationOutcome(
            .restored(restored), for: session, focusAfterRestore: false, recordsManualOpen: false,
        )
        try await authorize()
        return .restored(restored)
    }
}
