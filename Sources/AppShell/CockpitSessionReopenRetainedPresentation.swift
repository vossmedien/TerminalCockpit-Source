import CockpitInboxFeature
import Foundation
import ProjectFeature
import SessionFeature
import TerminalSwiftTermAdapter

extension CockpitRootView {
    /// A running remote frontend may hold an editable draft. Present its exact retained PTY
    /// without replacing the process or claiming that its optional backend is healthy.
    func presentRunningRemoteSession(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime,
        request: SessionReopenRequest, inbox: SessionReopenInbox,
    ) async throws {
        guard !session.isClaudeSession, let thread = session.threadID,
              let key = runtime.lifecycle.persistenceKey,
              key == "codex-cli-\(session.accountID.rawValue)-\(session.id.rawValue)" else {
            throw NativeControlError("RUNTIME_UNCONFIRMED: retained terminal key changed.")
        }
        let original = try runningSessionReopen(session)
        let hosted = try await Task.detached(priority: .utility) { () -> Bool in
            guard let host = TerminalHostClient.bundled(),
                  let sessions = try host.sessionsIfPresent() else { return false }
            return sessions.contains { $0.key == key && $0.attached && $0.processIdentifier == original.0 }
        }.value
        guard hosted, runtimeStore.runtime(for: session.id) === runtime,
              runtime.threadID == thread, try runningSessionReopen(session) == original else {
            throw NativeControlError("RUNTIME_UNCONFIRMED: original retained terminal changed.")
        }
        try requireSessionReopen(session, request: request, opening: false)
        CockpitSessionReopenControl.openingTargets[session.id] = request.id
        defer { CockpitSessionReopenControl.openingTargets.removeValue(forKey: session.id) }
        _ = try await Task.detached(priority: .utility) {
            try inbox.transition(id: request.id, expected: .queued, to: .opening)
        }.value
        try requireSessionReopen(session, request: request)
        guard try runningSessionReopen(session) == original else {
            throw NativeControlError("RUNTIME_UNCONFIRMED: original retained terminal changed.")
        }
        try releaseSessionLatchForReopen(session, request: request, runtime: runtime)
        guard let current = workspaceSessions.first(where: { $0.id == session.id }) else {
            throw NativeControlError("TARGET_CHANGED: original session disappeared.")
        }
        let presented = current.reattachedRetainedTerminal()
        runtime.updateDescriptor(presented)
        replaceWorkspaceSession(presented)
        guard await persistSessionsAndTiles() else { throw SessionCommandUIError.persistenceUnavailable }
        try await openTileForSessionReopen(presented, requestID: request.id)
        guard try runningSessionReopen(presented) == original else {
            throw NativeControlError("RUNTIME_UNCONFIRMED: original retained terminal changed.")
        }
        try await confirmPresentedRemoteSession(
            presented, runtime: runtime, original: original, request: request, inbox: inbox,
        )
    }

    private func confirmPresentedRemoteSession(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime, original: (Int32, Date),
        request: SessionReopenRequest, inbox: SessionReopenInbox,
    ) async throws {
        let proof = await retainedRemoteReopenLease(session)
        try requireSessionReopen(session, request: request)
        guard runtimeStore.runtime(for: session.id) === runtime,
              try runningSessionReopen(session) == original else { throw CancellationError() }
        if let proof {
            try await proof.lease.validateBinding()
            try requireSessionReopen(session, request: request)
            guard try runningSessionReopen(session) == original,
                  let arguments = RetainedTerminalProcessInspection.arguments(of: original.0),
                  CockpitSessionReopenControl.sameRemoteEndpoint(arguments, proof.arguments)
            else { throw CancellationError() }
            try await confirmSessionReopen(
                session, request: request, inbox: inbox, expected: .opening, phase: .opened,
            )
        } else {
            _ = try await Task.detached(priority: .utility) {
                try inbox.transition(
                    id: request.id, expected: .opening, to: .unknown,
                    runtimeIdentifier: "\(original.0)-\(original.1.timeIntervalSince1970)",
                    processID: original.0, processStartedAt: original.1, workingDirectory: session.path,
                    detail: "REMOTE_UNCONFIRMED: original terminal presented; backend unconfirmed, draft retained.",
                )
            }.value
        }
    }

    private func retainedRemoteReopenLease(_ session: WorkspaceSession)
        async -> (lease: NativeWorkReadLease, arguments: [String])? {
        guard let connector = orchestrationConnector, let commands = sessionCommands,
              let thread = session.threadID,
              let pid = runtimeStore.runtime(for: session.id)?.lifecycle.processIdentifier,
              let arguments = RetainedTerminalProcessInspection.arguments(of: pid) else { return nil }
        do {
            guard let connection = try await connector.existingTerminalConnection(
                accountID: session.accountID, sessionID: session.id,
                historyAccountID: session.effectiveHistoryAccountID,
            ), CockpitSessionReopenControl.sameRemoteEndpoint(arguments, connection.arguments),
            let lease = try await commands.nativeWorkReadLease(
                accountID: session.accountID, threadID: thread, sessionID: session.id,
            ), lease.historyAccountID == session.effectiveHistoryAccountID,
            lease.runtimeIdentifier == connection.runtimeIdentifier else { return nil }
            try await lease.validateBinding()
            return (lease, connection.arguments)
        } catch { return nil }
    }
}

extension CockpitSessionReopenControl {
    static func sameRemoteEndpoint(_ frontend: [String], _ backend: [String]) -> Bool {
        guard let endpoint = remoteEndpoint(frontend) else { return false }
        return endpoint == remoteEndpoint(backend)
    }

    private static func remoteEndpoint(_ arguments: [String]) -> String? {
        var endpoints: [String] = []
        for (index, argument) in arguments.enumerated() {
            if argument == "--remote" {
                guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") else { return nil }
                endpoints.append(arguments[index + 1])
            } else if argument.hasPrefix("--remote=") {
                endpoints.append(String(argument.dropFirst("--remote=".count)))
            }
        }
        guard endpoints.count == 1, let endpoint = endpoints.first, !endpoint.isEmpty else { return nil }
        return endpoint
    }
}
