import CockpitInboxFeature
import CoreDomain
import CryptoKit
import Foundation
import GitWorkspaceAdapter
import OrchestrationFeature
import ProjectFeature

@MainActor
enum CockpitTaskArtifactCleanup {
    private static var coordinator: TaskArtifactCleanupCoordinator?

    static var worker: TaskArtifactCleanupCoordinator {
        if let coordinator {
            return coordinator
        }
        let value = TaskArtifactCleanupCoordinator(
            journal: .init(), executor: TaskArtifactCleanupExecutor(git: CockpitGitWorkspace.executor),
        )
        coordinator = value
        return value
    }

    static func matches(_ manifest: TaskArtifactCleanupManifest, session: WorkspaceSession) -> Bool {
        !session.isClaudeSession && session.id.rawValue == manifest.sessionID
            && session.projectID.rawValue == manifest.projectID && session.accountID.rawValue == manifest.accountID
            && session.effectiveHistoryAccountID.rawValue == manifest.historyAccountID
            && session.threadID == manifest.threadID && session.path == manifest.workingDirectory
    }

    static func objectiveMatches(_ manifest: TaskArtifactCleanupManifest, objective: String?) -> Bool {
        guard let objective else { return false }
        return SHA256.hash(data: Data(objective.utf8)).map { String(format: "%02x", $0) }.joined()
            == manifest.goalObjectiveSHA256
    }
}

extension CockpitRootView {
    /// One existing maintenance dispatch, after the existing close paths; it never changes their deadline.
    func runTaskArtifactCleanupCycle() async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return }
        CockpitQuestionLoop.runDetached("task-artifact-cleanup") {
            await processTaskArtifactCleanup()
        }
    }

    private func processTaskArtifactCleanup() async {
        let worker = CockpitTaskArtifactCleanup.worker
        do {
            for receipt in try await worker.pending() {
                let manifest = receipt.manifest
                guard let session = allWorkspaceSessions.first(where: { $0.id.rawValue == manifest.sessionID }),
                      CockpitTaskArtifactCleanup.matches(manifest, session: session) else {
                    let held = try await worker.hold(
                        manifest.id, detail: "Ursprüngliche Session-/Account-/Thread-/CWDbindung fehlt. "
                            + "Owner muss dieselbe Identität klären.",
                    )
                    await announceTaskArtifactCleanup(held)
                    continue
                }
                // Open or unaccepted work remains pending; registering a manifest grants no closure authority.
                guard !workspaceTiles.isVisible(session.id),
                      completedWorkspaceTasks()[session.id] != nil else { continue }
                do {
                    let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
                    let result = try await CockpitTypingLock.tryRun(session.id) {
                        try await worker.run(manifest) {
                            try await authorizeTaskArtifactCleanup(
                                manifest,
                                registeredAt: receipt.registeredAt,
                                permit: permit,
                            )
                        }
                    }
                    await announceTaskArtifactCleanup(result)
                } catch {
                    let held = try await worker.hold(manifest.id, detail: error.localizedDescription)
                    await announceTaskArtifactCleanup(held)
                }
                // Expensive filesystem/host work for at most one original task per maintenance dispatch.
                break
            }
        } catch {
            CockpitOrchestrationLog.logger.error("task artifact cleanup receipt unavailable; no effect authorized")
        }
    }

    private func authorizeTaskArtifactCleanup(
        _ manifest: TaskArtifactCleanupManifest, registeredAt: TimeInterval, permit: CockpitGlobalStopPermit,
    ) async throws {
        try Task.checkCancellation()
        let session = try taskArtifactCleanupTarget(manifest, registeredAt: registeredAt, permit: permit)
        let goal = try await readSessionGoal(session)
        _ = try taskArtifactCleanupTarget(manifest, registeredAt: registeredAt, permit: permit)
        guard goal.state == .complete, goal.native?.createdAt == manifest.goalCreatedAt,
              CockpitTaskArtifactCleanup.objectiveMatches(manifest, objective: goal.objective) else {
            throw TaskArtifactCleanupError.stale
        }
    }

    private func taskArtifactCleanupTarget(
        _ manifest: TaskArtifactCleanupManifest, registeredAt: TimeInterval, permit: CockpitGlobalStopPermit,
    ) throws -> WorkspaceSession {
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
              let orchestration, !orchestration.isPaused, orchestration.state.settings.mode == .steer,
              let session = allWorkspaceSessions.first(where: { $0.id.rawValue == manifest.sessionID }),
              CockpitTaskArtifactCleanup.matches(manifest, session: session),
              !scopeStopped(session), !userPausedGoal(session), !waitsForUser(session.id),
              orchestration.projectLeadClosureRole(projectID: session.projectID, sessionID: session.id) == .nonLead,
              workspaceTiles.tiles.contains(where: { $0.sessionID == session.id && $0.visibility == .closed }),
              let closed = CockpitClosedTiles.record(for: session.id),
              closed.closedAt.timeIntervalSince1970 >= registeredAt,
              runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true,
              CockpitSessionReopenControl.openingTargets[session.id] == nil,
              !CockpitRestoreInFlight.sessions.contains(session.id),
              !CockpitSessionInputs.isDeliveringGoal(session.id),
              CockpitWorkerLinks.shared.queuedInputs[session.id]?.isEmpty != false,
              !NativeInstructionJournal.shared.records.values.contains(where: {
                  $0.receipt.target.sessionID == session.id
                      && ([.waiting, .sending, .submitted, .unknown].contains($0.receipt.phase)
                          || $0.receipt.needsGoalObservation)
              }) else { throw TaskArtifactCleanupError.stale }
        try taskArtifactCleanupAcceptance(manifest, session: session, orchestration: orchestration)
        return session
    }

    private func taskArtifactCleanupAcceptance(
        _ manifest: TaskArtifactCleanupManifest, session: WorkspaceSession, orchestration: OrchestrationController,
    ) throws {
        guard let task = completedWorkspaceTasks()[session.id], task.id.rawValue == manifest.taskID,
              task.source.nativeGoalCreatedAt == manifest.goalCreatedAt,
              CockpitTaskArtifactCleanup.objectiveMatches(manifest, objective: task.source.goal),
              CockpitCompletedSessionClosure.presentationWasDelivered(for: task, session: session) else {
            throw TaskArtifactCleanupError.stale
        }
        let link = CockpitWorkerLinks.shared.links[session.id]
        guard link?.delegationID == manifest.delegationID,
              link.map({
                  $0.reported && $0.accepted == true && $0.reportedAt != nil
                      && $0.worktree == manifest.workingDirectory
                      && manifest.artifacts.filter { $0.kind == .worktree }.allSatisfy { $0.branch == link?.branch }
              }) ?? true else {
            throw TaskArtifactCleanupError.stale
        }
        let acceptance = OrchestrationWorkPackageAcceptance(
            parentTaskID: task.id, packages: orchestration.state.workPackages, decisions: orchestration.state.journal,
        )
        guard acceptance == .none || acceptance.isAccepted else { throw TaskArtifactCleanupError.stale }
    }

    private func announceTaskArtifactCleanup(_ receipt: TaskArtifactCleanupReceipt) async {
        let lines = receipt.manifest.artifacts.enumerated().map { index, artifact in
            let object = receipt.objects[index]
            let measured = object.space.map {
                let delta = $0.after >= $0.before ? "+\($0.after - $0.before)" : "−\($0.before - $0.after)"
                return " · \($0.host.rawValue)/\($0.volumeUUID): frei vorher \($0.before) B, nachher \($0.after) B"
                    + " · beobachtetes Fenster \(delta) B"
            } ?? ""
            return "\(artifact.path): \(object.phase.rawValue) · \(object.detail)\(measured) · Owner \(artifact.owner)"
        }
        let id = SessionID(rawValue: receipt.manifest.sessionID)
        await orchestration?.noteSessionEvent(
            "Taskgebundene Artefaktbereinigung \(receipt.manifest.id):\n" + lines.joined(separator: "\n"),
            sessionID: id, sessionTitle: "Taskabschluss", failed: !receipt.objects.allSatisfy(\.phase.isAbsent),
            event: true,
        )
    }
}
