import CodexAPI
import CodexRuntime
import CoreDomain
import OrchestrationFeature

public extension IsolatedOrchestrationRuntime {
    func closeSession(accountID: AccountID, sessionID: SessionID) async throws {
        try await closeSession(accountID: accountID, sessionID: sessionID, adoptionWindow: .seconds(2))
    }

    /// Records the history account only for a proven retained backend no runtime holds yet; a live
    /// runtime keeps its own.
    func closeSession(accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID) async throws {
        try await closeSession(
            accountID: accountID, sessionID: sessionID, adoptionWindow: .seconds(2), historyAccountID: historyAccountID,
        )
    }
}

extension IsolatedOrchestrationRuntime {
    func closeSession(
        accountID: AccountID, sessionID: SessionID, adoptionWindow: Duration, historyAccountID: AccountID? = nil,
    ) async throws {
        let key = SessionKey(accountID: accountID, sessionID: sessionID)
        let runtime: CodexOrchestrationRuntime
        if let existing = sessions[key] {
            runtime = existing
        } else if let persistentServerHost {
            let scope = "\(accountID.rawValue.uuidString)/\(sessionID.rawValue.uuidString)"
            let state = await CodexSessionServerPolicy.retainedProcessState(scope: scope) {
                try await persistentServerHost.processIdentifier(for: $0)
            }
            // Actor reentrancy during the host lookup may have installed a runtime to close.
            if let existing = sessions[key] {
                runtime = existing
            } else {
                switch state {
                case .absent:
                    return
                case .present:
                    runtime = try provenRuntime(for: key, historyAccountID: historyAccountID)
                    // Stop a proven retained backend through owned ownership, as a reopen does: on
                    // 24.10. (build 1665) lead switches ended "nicht verbunden" until the coordinator's
                    // resume had reattached their retained backends, then closed them at once. The
                    // adoption is read-only discovery and never starts a server; without it the
                    // existing guarded cold stop below still runs. A STOP closes sessions one by one,
                    // so the adoption's RPC handshake (up to 15 s) gets a short window only. It is then
                    // cancelled and awaited: it must release its controller before the cold stop.
                    await Self.awaitAdoption(within: adoptionWindow) {
                        _ = try? await runtime.existingTerminalConnection(accountID: accountID)
                    }
                case .unknown:
                    runtime = try provenRuntime(for: key, historyAccountID: historyAccountID)
                }
            }
        } else {
            return
        }
        guard await runtime.terminateSession(accountID: accountID) else {
            // A failed local stop must retain its owning runtime for a later retry. Once the
            // local servers are gone, only the retained stop failed; evict that shut-down runtime
            // so the next attempt can construct a fresh controller for the same original scope.
            let pendingLocalStop = await runtime.hasServersPendingTermination()
            if !pendingLocalStop, sessions[key] === runtime {
                sessions[key] = nil
                watchers.removeValue(forKey: key)?.cancel()
            }
            throw OrchestrationError.unavailable
        }
        sessions[key] = nil
        historyAccounts[key] = nil
        watchers.removeValue(forKey: key)?.cancel()
        attachedThreads = attachedThreads.filter { $0.value != key }
    }

    /// Cancels an adoption still running after the window and awaits its unwinding, which
    /// detaches its controller; a cancelled handshake ends at once.
    private static func awaitAdoption(
        within window: Duration, _ adoption: @escaping @Sendable () async -> Void,
    ) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await adoption() }
            group.addTask { try? await Task.sleep(for: window) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Discovery was read-only; only a backend found (or not provably absent) reaches this bookkeeping.
    private func provenRuntime(for key: SessionKey, historyAccountID: AccountID?) throws -> CodexOrchestrationRuntime {
        historyAccounts[key] = historyAccountID ?? historyAccounts[key]
        return try runtime(for: key)
    }
}
