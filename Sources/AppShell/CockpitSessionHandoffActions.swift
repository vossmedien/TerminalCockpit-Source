import CodexAPI
import CoreDomain
import Foundation
import PersistenceAPI
import SessionFeature

extension CockpitRootView {
    func showAccountManagementFromHandoff() {
        pendingSessionHandoff = nil
        showsAccounts = true
    }

    func requestHandoff(_ reference: ProjectSessionReference, from current: WorkspaceSession) {
        Task {
            guard let sessionCommands else {
                showSessionError(SessionCommandError.accountUnavailable)
                return
            }
            let targets = await sessionCommands.accounts
            pendingSessionHandoff = PendingSessionHandoff(
                current: current,
                reference: reference,
                targetAccounts: targets,
                sourceIsActive: reference.status.isActivelyRunning,
                claudeAccounts: ClaudeAccountsController.shared.accounts.map { .init(id: $0.id, name: $0.alias) },
                deepSeekAccountIDs: Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id)),
            )
        }
    }

    func requestAccountHandoff(for session: WorkspaceSession) {
        if session.isClaudeSession {
            requestSwitchFromClaude(session)
            return
        }
        guard let reference = modelSwitchReference(for: session) else {
            showSessionErrorMessage(
                String(
                    localized: "Diese Session hat noch keinen Codex-Thread. Schick zuerst eine Nachricht. ",
                    bundle: .main,
                )
                    + String(localized: "Wähle den gewünschten Account beim Start der neuen Session.", bundle: .main),
            )
            return
        }
        requestHandoff(reference, from: session)
    }

    /// A new session on another account takes over with goal, plan and a limited history; a failure
    /// removes the new tile and rolls the handoff back.
    func performNewSessionHandoff(
        _ request: PendingSessionHandoff, targetAccountID: AccountID, policy: SessionHandoffTurnPolicy,
        context: CodexHandoffContext? = nil,
        authorize: @escaping @MainActor @Sendable () throws -> Void = {},
    ) async throws {
        var completedHandoff: SessionHandoffOutcome?
        var createdSessionID: SessionID?
        do {
            guard let sessionCommands, let reference = request.reference else {
                throw SessionCommandError.accountUnavailable
            }
            // "Neue Session mit Zusammenfassung" starts a process of its own: the saving mode's effect
            // check applies before anything runs (ADR 0057 point 4).
            try await requireStartSpendingAllowed(
                projectID: request.current.projectID, provider: spendingProvider(of: request.current)?.rawValue,
                model: request.current.model, effort: request.current.reasoning, account: targetAccountID,
                delegation: "handoff:\(request.current.id.rawValue.uuidString)",
            )
            let outcome = try await sessionCommands.handoff(
                reference,
                to: targetAccountID,
                turnPolicy: policy,
                expectedContext: context,
                authorize: authorize,
            )
            completedHandoff = outcome
            createdSessionID = try await installHandoff(outcome, from: request.current, authorize: authorize)
        } catch {
            if let createdSessionID {
                runtimeStore.remove(createdSessionID)
                workspaceSessions.removeAll { $0.id == createdSessionID }
            }
            if let completedHandoff {
                try? await sessionCommands?.rollbackHandoff(completedHandoff)
            }
            throw error
        }
    }

    func installHandoff(
        _ outcome: SessionHandoffOutcome,
        from current: WorkspaceSession,
        authorize: @escaping @MainActor @Sendable () throws -> Void = {},
    ) async throws -> SessionID {
        try authorize()
        let origin = PersistedHandoffOrigin(
            threadID: outcome.origin.threadID,
            accountID: outcome.origin.account.id,
            sessionName: outcome.origin.sessionName,
            accountName: outcome.origin.account.name,
        )
        let created = current.replacing(
            with: outcome.launch,
            id: SessionID(),
            project: project(for: outcome.launch.workingDirectory),
            handoffOrigin: origin,
        )
        guard windowRegistry.claim(created.id, for: currentWindowID) else {
            throw SessionCommandUIError.sessionOwnedByAnotherWindow
        }
        guard let runtime = runtimeStore.add(created) else {
            windowRegistry.release(created.id, for: currentWindowID)
            throw SessionCommandUIError.runtimeUnavailable
        }
        do {
            try await runtime.replaceDescriptor(
                created, configuration: outcome.launch.plan.configuration, authorizeLaunch: { try authorize() },
            )
        } catch {
            runtimeStore.remove(created.id)
            windowRegistry.release(created.id, for: currentWindowID)
            throw error
        }
        workspaceSessions.append(created)
        workspaceTiles.addVisible(created)
        if await persistSessionsAndTiles() {
            SessionGridCreationArrangement.shared.created(created)
        }
        focus(created)
        await reconcileSupervision()
        projectNotice = newHandoffNotice(messageCount: outcome.transferredMessageCount)
        await refreshSessionCatalog()
        return created.id
    }

    private func newHandoffNotice(messageCount: Int) -> ProjectNotice {
        ProjectNotice(
            title: String(localized: "Neue Zielsession erstellt", bundle: .main),
            message: String(
                localized: "\(messageCount) sichtbare Nachrichten wurden begrenzt übergeben. ",
                bundle: .main,
            )
                + String(localized: "Die Quellsession blieb erhalten.", bundle: .main),
        )
    }
}
