import CockpitInboxFeature
import CodexRuntime
import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

extension CockpitWorkerRecovery {
    /// A bound external worker can lose its unsaved tile before its first CLI input.
    static func isLostUnlinked(
        _ receipt: NativeInstructionReceipt, sessions: Set<SessionID>, remembered: Set<UUID>,
    ) -> Bool {
        guard let plan = receipt.launchPlan else { return false }
        return receipt.intentID.hasPrefix("worker-handoff:") && receipt.authorizationScope == "worker-handoff"
            && receipt.phase == .waiting && receipt.launchState == .bound
            && receipt.target.threadID == nil && receipt.observedThreadID == nil
            && plan.parentSessionID == nil
            && WorkerProvider(plan.providerIdentifier).map { ![.claude, .opencode].contains($0) } == true
            && !sessions.contains(receipt.target.sessionID) && remembered.contains(receipt.target.sessionID.rawValue)
    }
}

extension CockpitRootView {
    /// Reuse the durable target and original PTY; never manufacture another delegation or Goal.
    func relaunchUnlinkedWorkers() async {
        guard didBootstrapWorkspace, isPrimaryWindow else { return }
        let sessions = Set(allWorkspaceSessions.map(\.id))
        let remembered = CockpitRunningSessionMemory.load()
        for record in NativeInstructionJournal.shared.waitingRecords() {
            let receipt = record.receipt
            guard CockpitWorkerRecovery.isLostUnlinked(receipt, sessions: sessions, remembered: remembered),
                  let plan = receipt.launchPlan, plan.handoffID == receipt.intentID,
                  !CockpitScopeStopLatch.shared.blocks(
                      session: receipt.target.sessionID, project: receipt.target.projectID,
                  ) else { continue }
            let delegation = String(receipt.intentID.dropFirst("worker-handoff:".count))
            guard !CockpitWorkerRecovery.attempted.contains(delegation),
                  let project = projectController.projects.first(where: { $0.id == receipt.target.projectID }),
                  await GitWorktrees.exists(plan.workingDirectory) else { continue }
            let own = CockpitOrchestratorWorkers.all()[delegation]
            let external = DelegationInbox.standard.agentReceipt(id: delegation)
            guard own?.tile == receipt.target.sessionID.rawValue || external.map({
                $0.state == .started && $0.report == nil
                    && UUID(uuidString: $0.sessionID ?? "") == receipt.target.sessionID.rawValue
                    && UUID(uuidString: $0.accountID ?? "") == receipt.target.accountID.rawValue
            }) == true else { continue }
            CockpitWorkerRecovery.attempted.insert(delegation)
            do {
                try await reattachUnlinkedWorker(receipt, project: project, own: own, external: external)
            } catch {
                let detail = error.localizedDescription
                CockpitOrchestrationLog.logger.notice(
                    "unlinked \(delegation, privacy: .public) recovery unconfirmed: \(detail, privacy: .public)",
                )
            }
            CockpitWorkerRecovery.finished.insert(delegation)
        }
    }

    private func originalUnsentRuntimeIsGone(_ receipt: NativeInstructionReceipt) async throws -> Bool {
        guard let previous = receipt.observedRuntimeRevision else { return false }
        guard let began = receipt.launchBeganAt, began <= receipt.updatedAt else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        if try await NativeProcessRevision.isPresent(previous, launchWindow: began ... receipt.updatedAt) {
            return false
        }
        guard receipt.canRecoverUnsentLaunch, let plan = receipt.launchPlan, let commands = sessionCommands,
              try await !commands.nativeHistoryExists(
                  accountID: receipt.target.accountID, workingDirectory: plan.workingDirectory,
              ) else { throw NativeInstructionJournal.conflict(at: #fileID, line: #line) }
        return true
    }

    private func reattachUnlinkedWorker(
        _ receipt: NativeInstructionReceipt, project: PersistedProject,
        own: OrchestratorWorker?, external: ExternalDelegationReceipt?,
    ) async throws {
        guard let plan = receipt.launchPlan else { throw NativeInstructionJournal.conflict(at: #fileID, line: #line) }
        let delegation = String(receipt.intentID.dropFirst("worker-handoff:".count))
        let permit = try scopeWorkPermit(receipt.target.sessionID, project.id)
        let recovery = try await originalUnsentRuntimeIsGone(receipt)
        let tile = try await launchWorker(
            WorkerProvider.requested(plan.providerIdentifier), project: project, directory: plan.workingDirectory,
            preferring: nil, model: plan.model, reasoning: plan.reasoningEffort,
            accountID: receipt.target.accountID, taskClass: plan.taskClass,
            reservedSessionID: receipt.target.sessionID, placement: plan.placement,
            permissions: plan.permissions, spendingDelegation: delegation,
            authorizeLaunch: { try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit) },
        )
        guard tile == receipt.target.sessionID,
              let session = allWorkspaceSessions.first(where: { $0.id == tile }),
              Self.plannedWorkerMatches(receipt, session: session) else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        try await bindUnlinkedWorker(receipt, session: session, permit: permit, recovery: recovery)
        var worker = own ?? OrchestratorWorker(
            provider: plan.providerIdentifier, worktree: plan.workingDirectory, branch: plan.branch,
            tile: tile, startedAt: receipt.launchBeganAt ?? receipt.queuedAt,
        )
        worker.handoff = own?.handoff ?? .init(intentID: receipt.intentID, goal: external?.goal)
        CockpitOrchestratorWorkers.remember(worker, delegation: delegation)
        if let external {
            Task { await followExternalWorker(tile, receipt: external, inbox: .standard) }
        }
        CockpitOrchestrationLog.logger.notice(
            "delegation \(delegation, privacy: .public) unlinked original worker reattached",
        )
    }

    private func bindUnlinkedWorker(
        _ receipt: NativeInstructionReceipt, session: WorkspaceSession,
        permit: CockpitGlobalStopPermit, recovery: Bool,
    ) async throws {
        let actual = await nativeInstructionTarget(session)
        let journal = NativeInstructionJournal.shared
        if actual.runtimeRevision == receipt.observedRuntimeRevision {
            _ = try await journal.bindPlannedLaunch(receipt.intentID, to: actual)
        } else {
            guard recovery, let previous = receipt.observedRuntimeRevision else {
                throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
            }
            _ = try await journal.recoverUnsentLaunch(receipt.intentID, to: actual, previousRevision: previous) {
                guard try await originalUnsentRuntimeIsGone(receipt),
                      await nativeInstructionTarget(session) == actual,
                      !waitsForUser(session.id),
                      runtimeStore.runtime(for: session.id)?.lifecycle.lastUserKeystroke == nil else {
                    throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
                }
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            }
        }
    }
}
