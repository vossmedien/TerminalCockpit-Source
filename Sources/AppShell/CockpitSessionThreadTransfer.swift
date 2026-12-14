import CockpitInboxFeature
import CodexAPI
import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    @discardableResult
    func requireStoppedAccountProcesses(
        _ source: WorkspaceSession, stoppedReplacement: WorkspaceSession? = nil, check: () throws -> Void,
    ) async throws -> [OrchestrationProcessBinding] {
        try check()
        try requireStoppedFrontendBinding(source, replacement: stoppedReplacement)
        // A source just stopped may still settle (its backend ending, its receipts written, a context
        // released): an unsettled inspection is read again, and only one unsettled every time refuses (TC#123).
        var unsettled = SessionAccountTransferError(
            .processInspection, "Originalprozessbindungen während der Prüfung geändert.",
        )
        for attempt in 1 ... Self.stoppedProcessInspections {
            switch try await inspectStoppedAccountProcesses(source, check: check) {
            case let .settled(bindings):
                return bindings
            case let .unsettled(reason):
                unsettled = reason
            }
            let tile = source.id.rawValue.uuidString, detail = unsettled.detail
            CockpitOrchestrationLog.logger.notice(
                "stopped processes of \(tile, privacy: .public) unsettled (\(attempt)): \(detail, privacy: .public)",
            )
            guard attempt < Self.stoppedProcessInspections else { break }
            try await Task.sleep(for: .seconds(1))
        }
        throw unsettled
    }

    nonisolated static let stoppedProcessInspections = 5

    private enum StoppedProcessInspection {
        case settled([OrchestrationProcessBinding])
        case unsettled(SessionAccountTransferError)
    }

    private func inspectStoppedAccountProcesses(
        _ source: WorkspaceSession, check: () throws -> Void,
    ) async throws -> StoppedProcessInspection {
        let key = "codex-cli-\(source.accountID.rawValue)-\(source.id.rawValue)"
        let before = await orchestration?.existingProcessBindings() ?? .init(sourceAvailable: false)
        let host = await Task.detached { CockpitResourceHostObservation.read() }.value
        let scope = "\(source.accountID.rawValue.uuidString)/\(source.id.rawValue.uuidString)"
        let lookup: @Sendable (String) async throws -> Int32? = { key in
            switch host {
            case .absent: return nil
            case let .available(inventory):
                guard inventory.peerIdentity.isCurrent else {
                    throw SessionAccountTransferError(.processInspection, "Die PTY-Host-Identität ist nicht bestätigt.")
                }
                return inventory.sessions.first(where: { $0.key == key })?.processIdentifier
            case .unavailable:
                throw SessionAccountTransferError(.processInspection, "Der PTY-Host konnte nicht geprüft werden.")
            }
        }
        let retained = await CodexSessionServerPolicy.retainedProcessState(scope: scope, lookup: lookup)
        // Partial metadata from an aborted start stays unknown to the receipt reader; only the
        // unrecorded-start proof may call it ended. Without it, every transfer of the tile waits.
        let unrecordedEnded = retained == .unknown
            ? await CodexSessionServerPolicy.unrecordedStartEnded(scope: scope, lookup: lookup)
            : false
        let after = await orchestration?.existingProcessBindings() ?? .init(sourceAvailable: false)
        try check()
        let frontendAbsent = Self.stoppedAccountFrontendIsAbsent(host, key: key)
        guard Self.stoppedAccountProcessBindingsMatch(source, before: before, after: after) else {
            return .unsettled(.init(.processInspection, "Originalprozessbindungen während der Prüfung geändert."))
        }
        if let failure = Self.stoppedAccountProcessFailure(
            source, runtimes: after, retained: retained, frontendAbsent: frontendAbsent,
            unrecordedStartEnded: unrecordedEnded,
        ) {
            return .unsettled(failure)
        }
        return .settled(Self.stoppedAccountProcessBindings(source, runtimes: after))
    }

    private func requireStoppedFrontendBinding(_ source: WorkspaceSession, replacement: WorkspaceSession?) throws {
        let key = "codex-cli-\(source.accountID.rawValue)-\(source.id.rawValue)"
        let runtime = runtimeStore.runtime(for: source.id)
        var localKey = key
        if let replacement {
            guard replacement.id == source.id, replacement.projectID == source.projectID,
                  runtime?.lifecycle.isRunning != true, runtime?.lifecycle.processIdentifier == nil,
                  runtime?.accountID == replacement.accountID, runtime?.threadID == replacement.threadID else {
                throw SessionAccountTransferError(.sourceValidation, "Gestoppte Transaktionsruntime wurde geändert.")
            }
            localKey = replacement.isClaudeSession ? "session-\(source.id.rawValue.uuidString)"
                : "codex-cli-\(replacement.accountID.rawValue)-\(source.id.rawValue)"
        }
        if let existingKey = runtime?.lifecycle.persistenceKey, existingKey != localKey {
            throw SessionAccountTransferError(.sourceValidation, "Die ursprüngliche Runtimebindung wurde geändert.")
        }
    }

    static func stoppedAccountProcessBindingsMatch(
        _ source: WorkspaceSession, before: OrchestrationProcessBindings, after: OrchestrationProcessBindings,
    ) -> Bool {
        before.sourceAvailable && after.sourceAvailable
            && stoppedAccountProcessBindings(source, runtimes: before)
            == stoppedAccountProcessBindings(source, runtimes: after)
    }

    private static func stoppedAccountProcessBindings(
        _ source: WorkspaceSession, runtimes: OrchestrationProcessBindings,
    ) -> [OrchestrationProcessBinding] {
        runtimes.bindings.filter {
            $0.sessionID == source.id || $0.contexts.contains(where: { $0.sessionID == source.id })
        }
    }

    private static func stoppedAccountFrontendIsAbsent(_ host: CockpitResourceHostObservation, key: String) -> Bool {
        switch host {
        case .absent: true
        case let .available(inventory):
            inventory.peerIdentity.isCurrent && !inventory.sessions.contains(where: { $0.key == key })
        case .unavailable: false
        }
    }

    static func stoppedAccountProcessesAreAbsent(
        _ source: WorkspaceSession, runtimes: OrchestrationProcessBindings,
        retained: CodexSessionServerPolicy.RetainedProcessState, frontendAbsent: Bool,
    ) -> Bool {
        stoppedAccountProcessFailure(
            source, runtimes: runtimes, retained: retained, frontendAbsent: frontendAbsent,
        ) == nil
    }

    static func stoppedAccountProcessFailure(
        _ source: WorkspaceSession, runtimes: OrchestrationProcessBindings,
        retained: CodexSessionServerPolicy.RetainedProcessState, frontendAbsent: Bool,
        unrecordedStartEnded: Bool = false,
    ) -> SessionAccountTransferError? {
        // A receipt reader that cannot decide stays unknown; the unrecorded-start proof (free
        // controller lock, no receipt, no process naming the token) may call that scope ended.
        let provablyAbsent = retained == .absent || (retained == .unknown && unrecordedStartEnded)
        guard runtimes.sourceAvailable, retained != .unknown || unrecordedStartEnded else {
            return .init(.processInspection, "Die ursprünglichen Prozesse konnten nicht vollständig geprüft werden.")
        }
        guard provablyAbsent, frontendAbsent else {
            return .init(.processInspection, "Originalterminal oder Originalbackend nicht bestätigt beendet.")
        }
        let absent = stoppedAccountProcessBindings(source, runtimes: runtimes).allSatisfy {
            $0.accountID == source.accountID && $0.state == .unobserved && $0.identity == nil
                && $0.contexts.allSatisfy {
                    $0.accountID == source.accountID && $0.projectID == source.projectID
                        && $0.sessionID == source.id && $0.threadID == source.threadID
                }
        }
        return absent ? nil : .init(
            .processInspection, "Originalprozessbindung belegt oder unbestätigt; keine Umbindung.",
        )
    }

    /// Changes native authentication while retaining the original history and goal store.
    @discardableResult
    func performThreadTransfer(
        _ request: PendingSessionHandoff, targetAccountID: AccountID,
        modelSelection: SessionModelSelection? = nil,
        allowsNativeGoalRecreation _: Bool,
        restoreAfterTransfer: Bool = true,
        transition: CockpitAccountSwitchTransition? = nil,
        authorize: @escaping @MainActor @Sendable () throws -> Void = {},
    ) async throws -> WorkspaceSession {
        let current = request.runtimeTarget
        let target = SessionRuntimeTarget(
            provider: current.provider, accountID: targetAccountID,
            model: modelSelection?.model ?? current.model,
            reasoningEffort: modelSelection?.reasoningEffort ?? current.reasoningEffort,
        )
        if runtimeStore.runtime(for: request.current.id)?.lifecycle.isRunning != true {
            return try await configureStoppedAccount(
                request.current, target: target, permissions: request.current.permissions,
                transition: transition, authorize: authorize,
            )
        }
        var options = RuntimeSwitchOptions(policy: .interruptActiveTurn)
        options.leavesTargetStopped = !restoreAfterTransfer
        try await performRuntimeSwitch(
            request.current, request: request, from: current, to: target,
            options: options, transition: transition, authorize: authorize,
        )
        guard let updated = workspaceSessions.first(where: { $0.id == request.current.id }) else {
            throw RuntimeJournalError.bindingChanged
        }
        return updated
    }

    func requireThreadTransferSource(_ source: WorkspaceSession, permit: CockpitGlobalStopPermit) throws {
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        try CockpitScopeStopLatch.shared.requireAllowed(session: source.id, project: source.projectID)
        try requireAccountTransferLeadInputClear(source)
        guard let current = workspaceSessions.first(where: { $0.id == source.id }),
              RuntimeSwitchSourceBinding(current) == RuntimeSwitchSourceBinding(source) else {
            throw SessionAccountTransferError(
                .sourceValidation, "Originale Session-, Thread- oder Historybindung geändert.",
            )
        }
    }
}
