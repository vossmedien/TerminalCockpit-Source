import CodexAPI
import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature

struct RetiringCoordinator {
    let accountID: AccountID
    let runtime: CodexOrchestrationRuntime
    let stopTask: Task<Bool, Never>
    let attemptID: UUID
}

public extension IsolatedOrchestrationRuntime {
    func models(accountID: AccountID) async throws -> [CodexModelOption] {
        try await coordinator.models(accountID: accountID)
    }

    func evaluate(
        accountID: AccountID, threadID: String?, prompt: String,
        model: OrchestrationModelSelection?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment {
        try await evaluate(
            accountID: accountID, threadID: threadID, prompt: prompt, model: model, reads: .none, authorize: authorize,
        )
    }

    func evaluate(
        accountID: AccountID, threadID: String?, prompt: String,
        model: OrchestrationModelSelection?, reads: OrchestrationCoordinatorReads,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment {
        try await evaluate(
            accountID: accountID, threadID: threadID, prompt: prompt, model: model, reads: reads,
            authorize: authorize, willDispatch: {},
        )
    }

    func evaluate(
        accountID: AccountID, threadID: String?, prompt: String,
        model: OrchestrationModelSelection?, reads: OrchestrationCoordinatorReads,
        authorize: @escaping @Sendable () async throws -> Void,
        willDispatch: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationAssessment {
        if let model, model.effectiveProvider == .claudeCode {
            // Claude coordinates without a Codex catalog of its own bookkeeping account.
            let catalogs = try await coordinator.modelCatalogs(for: prompt, coordinator: nil)
            let augmented = try CodexOrchestrationRuntime.appendingCatalogs(catalogs, to: prompt)
            try await authorize()
            return try await evaluateClaude(
                accountID: accountID, prompt: augmented, model: model, reads: reads, authorize: authorize,
                willDispatch: willDispatch,
            )
        }
        if let model, model.effectiveProvider == .openCode {
            return try await openCodeCoordinator.evaluate(
                prompt: prompt, model: model, authorize: authorize, willDispatch: willDispatch,
            )
        }
        let codexThreadID = threadID.flatMap {
            $0.hasPrefix(ClaudeCoordinatorEvaluator.threadPrefix) ? nil : $0
        }
        return try await coordinator.evaluate(
            accountID: accountID, threadID: codexThreadID, prompt: prompt,
            model: model, authorize: authorize, willDispatch: willDispatch,
        )
    }

    func cancelEvaluation() async {
        await coordinator.cancelEvaluation()
        await claudeCoordinator.cancel()
        await openCodeCoordinator.cancel()
    }

    func startFreshCoordinatorThread(accountID: AccountID) async {
        await coordinator.startFreshCoordinatorThread(accountID: accountID)
    }

    func currentCoordinatorThreadID(accountID: AccountID) async -> String? {
        await coordinator.currentCoordinatorThreadID(accountID: accountID)
    }

    func restoreCoordinatorThread(
        accountID: AccountID, threadID: String, permissions: SessionPermissionConfiguration,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        try await coordinator.restoreCoordinatorThread(
            accountID: accountID, threadID: threadID, permissions: permissions, authorize: authorize,
        )
    }

    func attach(
        context: OrchestrationSessionContext, existingRetainedOnly: Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationSessionContext {
        guard existingRetainedOnly else { return try await attach(context: context, authorize: authorize) }
        try await authorize()
        guard let threadID = context.identity.threadID else { throw OrchestrationError.notManaged }
        let key = key(for: context.identity)
        let threadKey = ThreadKey(accountID: historyAccounts[key] ?? key.accountID, threadID: threadID)
        guard attachedThreads[threadKey].map({ $0 == key }) ?? true else { throw OrchestrationError.notManaged }
        let runtime = try existingRuntime(for: context.identity)
        let attached = try await runtime.attach(
            context: context, existingRetainedOnly: true, authorize: authorize,
        )
        guard !stopped, sessions[key] === runtime,
              (historyAccounts[key] ?? key.accountID) == threadKey.accountID else { throw OrchestrationError.stale }
        attachedThreads[threadKey] = key
        return attached
    }

    func existingTerminalConnection(
        accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID,
    ) async throws -> OrchestrationTerminalConnection? {
        let key = SessionKey(accountID: accountID, sessionID: sessionID)
        guard sessions[key] == nil || (historyAccounts[key] ?? accountID) == historyAccountID else {
            throw OrchestrationError.notManaged
        }
        if let runtime = sessions[key] {
            return try await runtime.existingTerminalConnection(accountID: accountID)
        }
        guard let persistentServerHost else { return nil }
        let scope = "\(accountID.rawValue.uuidString)/\(sessionID.rawValue.uuidString)"
        let state = await CodexSessionServerPolicy.retainedProcessState(scope: scope) {
            try await persistentServerHost.processIdentifier(for: $0)
        }
        guard case .present = state else { return nil }
        // Discovery above was read-only. Only a proven backend reaches this local bookkeeping.
        historyAccounts[key] = historyAccountID
        return try await runtime(for: key).existingTerminalConnection(accountID: accountID)
    }

    func existingWorkerLaunchProof(
        accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID, threadID: String?,
    ) async throws -> OrchestrationExistingLaunchProof? {
        guard try await existingTerminalConnection(
            accountID: accountID, sessionID: sessionID, historyAccountID: historyAccountID,
        ) != nil else { return nil }
        let key = SessionKey(accountID: accountID, sessionID: sessionID)
        guard let runtime = sessions[key] else { return nil }
        let proof = try await runtime.existingWorkerLaunchProof(
            accountID: accountID, sessionID: sessionID, historyAccountID: historyAccountID, threadID: threadID,
        )
        guard !stopped, sessions[key] === runtime,
              (historyAccounts[key] ?? accountID) == historyAccountID else { throw OrchestrationError.stale }
        return proof?.validating {
            guard await self.existingLaunchProofIsCurrent(runtime, for: key, historyAccountID: historyAccountID)
            else { throw OrchestrationError.stale }
        }
    }

    private func existingLaunchProofIsCurrent(
        _ runtime: CodexOrchestrationRuntime, for key: SessionKey, historyAccountID: AccountID,
    ) -> Bool {
        !stopped && sessions[key] === runtime && (historyAccounts[key] ?? key.accountID) == historyAccountID
    }

    func restoreExistingWorkerLaunch(
        proof: OrchestrationExistingLaunchProof, context: OrchestrationSessionContext,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationExistingLaunchProof? {
        let key = SessionKey(accountID: proof.accountID, sessionID: proof.sessionID)
        let threadKey = ThreadKey(accountID: proof.historyAccountID, threadID: proof.threadID)
        guard !stopped, let runtime = sessions[key],
              (historyAccounts[key] ?? key.accountID) == proof.historyAccountID else { return nil }
        let check: @Sendable () async throws -> Void = {
            guard await self.existingLaunchProofIsCurrent(runtime, for: key, historyAccountID: proof.historyAccountID),
                  await self.attachedThreads[threadKey].map({ $0 == key }) ?? true
            else { throw OrchestrationError.stale }
        }
        let renew: @Sendable () async throws -> Void = {
            try await check(); try await authorize(); try await check()
        }
        try await renew()
        let result = try await runtime.restoreExistingWorkerLaunch(proof: proof, context: context, authorize: renew)
        try await renew()
        // Later binding advances the caller's launch receipt; retain only the live runtime mapping here.
        return result?.validating(check)
    }

    func existingRetainedGoalLease(
        accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID, threadID: String,
    ) async throws -> OrchestrationRetainedGoalLease? {
        let key = SessionKey(accountID: accountID, sessionID: sessionID)
        guard sessions[key] == nil || (historyAccounts[key] ?? accountID) == historyAccountID,
              let terminal = try await existingTerminalConnection(
                  accountID: accountID, sessionID: sessionID, historyAccountID: historyAccountID,
              )
        else { return nil }
        let runtime = try runtime(for: key)
        guard let lease = try await runtime.existingRetainedGoalLease(
            accountID: accountID, sessionID: sessionID,
            historyAccountID: historyAccountID, threadID: threadID,
        ), terminal.runtimeIdentifier == lease.runtimeIdentifier
        else { return nil }
        let validate: @Sendable () async throws -> Void = {
            guard await self.retainedGoalLeaseBindingIsCurrent(
                runtime, for: key, historyAccountID: historyAccountID,
            ) else {
                throw OrchestrationError.notManaged
            }
            try await lease.validateBinding()
            guard await self.retainedGoalLeaseBindingIsCurrent(
                runtime, for: key, historyAccountID: historyAccountID,
            ) else {
                throw OrchestrationError.notManaged
            }
        }
        return .init(
            sessionID: sessionID, accountID: accountID, historyAccountID: historyAccountID,
            threadID: threadID, runtimeIdentifier: lease.runtimeIdentifier, validateBinding: validate,
            readGoal: { try await lease.readGoal() },
            reactivate: { expected, authorize in
                try await lease.reactivate(expectedGoal: expected, authorize: authorize)
            },
        )
    }

    private func retainedGoalLeaseBindingIsCurrent(
        _ runtime: CodexOrchestrationRuntime, for key: SessionKey, historyAccountID: AccountID,
    ) -> Bool {
        !stopped && sessions[key] === runtime && historyAccounts[key] == historyAccountID
    }

    func terminalConnection(
        accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID,
    ) async throws -> OrchestrationTerminalConnection {
        let key = SessionKey(accountID: accountID, sessionID: sessionID)
        guard sessions[key] == nil || (historyAccounts[key] ?? accountID) == historyAccountID else {
            throw OrchestrationError.notManaged
        }
        historyAccounts[key] = historyAccountID
        return try await terminalConnection(accountID: accountID, sessionID: sessionID)
    }

    func closeCoordinator(accountID: AccountID) async throws {
        guard !stopped else { throw OrchestrationError.unavailable }
        while true {
            if let previous = retiringCoordinator {
                guard previous.accountID == accountID else { throw OrchestrationError.unavailable }
                let stopped = await previous.stopTask.value
                guard retiringCoordinator?.attemptID == previous.attemptID else { continue }
                if stopped {
                    retiringCoordinator = nil
                    return
                }
                // A failed writer remains the only stop authority. Start a fresh stop attempt
                // only for that same writer; the published coordinator keeps serving chats.
                let retry = RetiringCoordinator(
                    accountID: accountID, runtime: previous.runtime,
                    stopTask: Task { await previous.runtime.terminateSession(accountID: accountID) },
                    attemptID: UUID(),
                )
                retiringCoordinator = retry
                let retried = await retry.stopTask.value
                guard retiringCoordinator?.attemptID == retry.attemptID else { continue }
                guard retried else { throw OrchestrationError.unavailable }
                retiringCoordinator = nil
                return
            }

            // Publish the successor before the old writer reaches its first suspension point.
            // The old runtime remains in `retiringCoordinator`, so a failed stop can only be
            // retried against that original writer and can never be claimed by a new chat.
            let retiring = coordinator
            let successor = coordinatorFactory(localSpawnAdmission)
            coordinator = successor
            let retirement = RetiringCoordinator(
                accountID: accountID, runtime: retiring,
                stopTask: Task { await retiring.terminateSession(accountID: accountID) },
                attemptID: UUID(),
            )
            retiringCoordinator = retirement
            let stopped = await retirement.stopTask.value
            guard retiringCoordinator?.attemptID == retirement.attemptID else { continue }
            guard stopped else { throw OrchestrationError.unavailable }
            retiringCoordinator = nil
            return
        }
    }

    func bindCoordinatorHistory(accountID: AccountID, historyAccountID: AccountID) async throws {
        try await profileResolver.bindCoordinator(accountID: accountID, historyAccountID: historyAccountID)
    }

    func bindCoordinatorHistory(
        accountID: AccountID, historyAccountID: AccountID, authorize: @Sendable () async throws -> Void,
    ) async throws {
        try await profileResolver.bindCoordinator(
            accountID: accountID, historyAccountID: historyAccountID, authorize: authorize,
        )
    }

    func startFreshCoordinatorThread(
        accountID: AccountID, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        try await coordinator.startFreshCoordinatorThread(accountID: accountID, authorize: authorize)
    }
}
