import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature
import PerformanceSupport
import TerminalHostProtocol
import TerminalHostRuntimeAdapter

extension CockpitResourceComposition {
    func refreshHostResources() async {
        do {
            hostStatus = try await Task.detached(priority: .utility) {
                try HostStartAdmissionClient().resources()
            }.value
            hostReadFailed = false
        } catch {
            hostReadFailed = true
        }
    }

    var hasMemoryPressure: Bool {
        guard HostMemoryAdmissionPolicy.isEnabled, !hostReadFailed, let resources = hostStatus?.resources,
              resources.isFresh(at: Date()) else { return false }
        return resources.pressure == .warning || resources.pressure == .critical
    }

    func nativeSpawnCallbacks(
        accountID: AccountID, binding: String, original: CockpitNativeStartBinding, projectID: ProjectID?,
        validateBinding: @MainActor () throws -> Void,
    ) async throws -> (
        begin: @Sendable () throws -> Void, finish: @Sendable () throws -> Void,
    ) {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try CockpitAccountWorkReserve.shared.requireWork(accountID)
        try validateBinding()
        try await prepareManagementHost()
        func revalidate() throws {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try CockpitAccountWorkReserve.shared.requireWork(accountID)
            try validateBinding()
        }
        if await hostLacksAdmission() {
            // No host ledger to re-check at spawn: re-check once more after the host read.
            try revalidate()
            return (begin: {}, finish: {})
        }
        let reservation = try await reserveStart(
            accountID: accountID, sessionID: original.sessionID, projectID: projectID, scope: original.scope,
            binding: "backend/" + binding,
            userInitiated: original.sessionID.map(manualStarts.contains) == true, validate: { try revalidate() },
        )
        guard let cancellation = startCancellations[reservation.ticket.request.requestID] else {
            throw CockpitResourceControlError.startUnconfirmed
        }
        return localStartCallbacks(reservation, cancellation: cancellation)
    }

    private func localStartCallbacks(
        _ reservation: HostStartReservation, cancellation: CockpitResourceStartCancellation,
    ) -> (begin: @Sendable () throws -> Void, finish: @Sendable () throws -> Void) {
        let callbacks = HostStartAdmissionClient().runtimeCallbacks(for: reservation)
        let settled: @Sendable () -> Void = {
            Task { @MainActor in
                await self.settleTerminalStart(.init(kind: .local, reservation: reservation), attempted: true)
            }
        }
        let claim = CockpitLocalStartClaim()
        giveUpUnbegunStart(reservation, claim: claim)
        return (
            begin: {
                guard claim.begin() else { throw CockpitResourceControlError.startUnconfirmed }
                do {
                    try cancellation.validate()
                    try callbacks.begin()
                    try cancellation.validate()
                } catch { settled(); throw error }
            },
            finish: {
                defer { settled() }
                try callbacks.finish()
            },
        )
    }

    private func giveUpUnbegunStart(_ reservation: HostStartReservation, claim: CockpitLocalStartClaim) {
        let limit = unbegunStartLimit
        Task { @MainActor in
            try? await Task.sleep(for: limit)
            guard claim.abandon() else { return }
            let binding = reservation.ticket.request.binding
            CockpitOrchestrationLog.logger.notice("local start given up before begin: \(binding, privacy: .public)")
            await settleTerminalStart(.init(kind: .local, reservation: reservation), attempted: false)
        }
    }
}

extension CockpitResourceComposition {
    /// Coordinator start failures that are retried with the next evaluation instead of pausing it:
    /// an open original, a host that is briefly unreachable or restarting, or a dropped answer.
    /// A host refusal or an unsupported host is a real answer and keeps its existing handling.
    nonisolated static func defersCoordinatorStart(_ error: Error) -> Bool {
        switch error {
        case let error as CockpitResourceControlError: [.startUnconfirmed, .startInFlight].contains(error)
        case let error as HostAdmissionClientError:
            [.startWaiting, .unavailable, .identityChanged, .invalidResponse].contains(error)
        case let error as HostSocketError: [.closed, .timedOut].contains(error)
        default: false
        }
    }

    nonisolated static func deferringCoordinatorStart(_ step: () throws -> Void) throws {
        do { try step() } catch where defersCoordinatorStart(error) {
            logDeferredCoordinatorStart(error)
            throw OrchestrationError.unavailable
        }
    }

    /// The user sees "nicht verbunden" for all of these; only this line names which one it was.
    nonisolated static func logDeferredCoordinatorStart(_ error: Error) {
        let reason = String(describing: error)
        CockpitOrchestrationLog.logger.notice("coordinator start deferred: \(reason, privacy: .public)")
    }
}

extension CockpitRootView {
    /// Installed before bootstrap can ask a native runtime for its first connection.
    func configureResourceRuntime() async {
        let resources = CockpitResourceComposition.shared
        guard !resources.runtimeConfigured,
              let configuring = orchestrationConnector as? any OrchestrationSpawnAdmissionConfiguring else { return }
        await configuring.configureLocalSpawnAdmission { account, generation in
            let original = try CockpitNativeStartBinding(accountID: account, binding: generation)
            let project = try await resourceNativeStartProject(original.sessionID, accountID: account)
            do {
                let callbacks = try await nativeSpawnCallbacks(resources, account, generation, original, project)
                guard original.sessionID == nil else { return callbacks }
                return (
                    begin: { try CockpitResourceComposition.deferringCoordinatorStart(callbacks.begin) },
                    finish: { try CockpitResourceComposition.deferringCoordinatorStart(callbacks.finish) },
                )
            } catch where original.sessionID == nil && CockpitResourceComposition.defersCoordinatorStart(error) {
                // An open coordinator original or a briefly unreachable host defers this evaluation
                // only; it never pauses the coordinator (19.10. 23:10 host error paused it).
                CockpitResourceComposition.logDeferredCoordinatorStart(error)
                await reconcileStaleResourceStarts()
                throw OrchestrationError.unavailable
            }
        }
        await configurePersistentResourceRuntime(resources)
        resources.runtimeConfigured = true
    }

    private func nativeSpawnCallbacks(
        _ resources: CockpitResourceComposition, _ account: AccountID, _ generation: String,
        _ original: CockpitNativeStartBinding, _ project: ProjectID?,
    ) async throws -> (begin: @Sendable () throws -> Void, finish: @Sendable () throws -> Void) {
        try await resources.nativeSpawnCallbacks(
            accountID: account, binding: generation, original: original, projectID: project,
            validateBinding: nativeStartValidator(resources, account, original, project),
        )
    }

    private func configurePersistentResourceRuntime(_ resources: CockpitResourceComposition) async {
        guard let configuring = orchestrationConnector as? any CodexHostStartAdmissionConfiguring
        else { return }
        await configuring.configurePersistentHostStartAdmission { binding in
            let account = try CockpitResourceComposition.persistentHostStartAccountID(binding: binding)
            let original = try CockpitNativeStartBinding(accountID: account, binding: binding)
            let project = try await resourceNativeStartProject(original.sessionID, accountID: account)
            let validator = await nativeStartValidator(resources, account, original, project)
            do {
                return try await resources.persistentHostStartAdmission(
                    accountID: account, binding: binding, original: original, projectID: project,
                    validateBinding: validator,
                )
            } catch where original.sessionID == nil && CockpitResourceComposition.defersCoordinatorStart(error) {
                CockpitResourceComposition.logDeferredCoordinatorStart(error)
                await reconcileStaleResourceStarts()
                throw OrchestrationError.unavailable
            }
        }
    }

    private func nativeStartValidator(
        _ resources: CockpitResourceComposition, _ account: AccountID,
        _ original: CockpitNativeStartBinding, _ project: ProjectID?,
    ) -> @MainActor @Sendable () throws -> Void {
        {
            guard try resourceNativeStartProject(original.sessionID, accountID: account) == project else {
                throw CockpitResourceControlError.bindingChanged
            }
            try CockpitScopeStopLatch.shared.requireAllowed(session: original.sessionID, project: project)
            if let id = original.sessionID {
                try resources.requireMaterialization(id)
            }
        }
    }

    private func resourceNativeStartProject(_ id: SessionID?, accountID: AccountID) throws -> ProjectID? {
        guard let id else { return nil }
        if let session = workspaceSessions.first(where: { $0.id == id }) {
            guard session.accountID == accountID else { throw CockpitResourceControlError.bindingChanged }
            return session.projectID
        }
        guard let pending = CockpitResourceComposition.shared.nativeStartContexts[id],
              pending.account == accountID else {
            throw CockpitResourceControlError.bindingChanged
        }
        return pending.project
    }
}

extension CockpitRootView {
    /// The global permit for a start into `project`, refused while that tile or project is stopped.
    func scopeWorkPermit(_ session: SessionID?, _ project: ProjectID) throws -> CockpitGlobalStopPermit {
        try CockpitScopeStopLatch.shared.requireWorkAllowed(session: session, project: project)
    }
}

extension CockpitRootView {
    func resourceTerminalConnection(
        connector: any OrchestrationSessionConnecting, accountID: AccountID, sessionID: SessionID, projectID: ProjectID,
    ) async throws -> OrchestrationTerminalConnection {
        let resources = CockpitResourceComposition.shared
        resources.nativeStartContexts[sessionID] = (accountID, projectID)
        defer { resources.nativeStartContexts[sessionID] = nil }
        return try await connector.terminalConnection(
            accountID: accountID, sessionID: sessionID, historyAccountID: accountID,
        )
    }
}

extension CockpitRootView {
    func resourceLaunchAuthorization(
        _ accountID: AccountID, sessionID: SessionID?, projectID: ProjectID, permit: CockpitGlobalStopPermit,
        additional: (@MainActor () throws -> Void)?,
    ) -> @MainActor @Sendable () throws -> Void {
        {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try CockpitScopeStopLatch.shared.requireAllowed(session: sessionID, project: projectID)
            try CockpitAccountWorkReserve.shared.requireWork(accountID)
            try additional?()
        }
    }
}
