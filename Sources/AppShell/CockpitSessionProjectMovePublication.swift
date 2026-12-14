import CoreDomain
import Foundation
import PersistenceAPI

extension CockpitRootView {
    func persistSessionProjectMove(
        _ move: SessionProjectMoveRequest, proof: SessionProjectMoveProof, authorize: @Sendable () throws -> Void,
        revalidate: @MainActor () async throws -> Void,
    ) async throws {
        try await SessionProjectMoveWorkspaceMutation.shared.withMutation {
            try await revalidate()
            try authorize()
            // An archived (closed, ended) session moves like any other: it comes back hot first, and the
            // archive pass leaves it hot while the move awaits its commit.
            windowRegistry.unarchive([move.source.sessionID])
            windowRegistry.pinHot(move.source.sessionID)
            guard let original = windowRegistry.hotSession(for: move.source.sessionID),
                  try projectMoveBinding(original) == move.source else { throw SessionProjectMoveError.sourceChanged }
            guard proof.threadID == move.source.threadID, proof.workingDirectory == move.destination.workingDirectory,
                  let project = projectController.projects.first(where: { $0.id == move.destination.projectID }) else {
                throw SessionProjectMoveError.nativeUnconfirmed
            }
            _ = try original.movedProject(using: move, project: project)
            guard let orchestration, let expected = original.persistedReference else {
                throw SessionProjectMoveError.persistenceFailed
            }
            let committed = try await orchestration.commitSessionProjectMove(
                move,
                expectedSource: expected,
                authorize: authorize,
            )
            // Reuse the committed timestamp so a second move's exact-source CAS sees the same descriptor.
            guard let latest = revivedSession(where: { $0.id == original.id }),
                  try projectMoveBinding(latest) == move.source else { throw SessionProjectMoveError.sourceChanged }
            let moved = try latest.movedProject(using: move, project: project, at: committed.updatedAt)
            // All sessions: the tile collection is rebuilt from them, archived closed tiles included.
            let next = allWorkspaceSessions.map { $0.id == original.id ? moved : $0 }
            let tiles = workspaceTiles.movingProject(
                of: move,
                before: allWorkspaceSessions,
                after: next,
                at: committed.updatedAt,
            )
            // The original descriptor is published only after the native CWD and durable projection agree.
            persistenceController.acknowledgeSessionProjectMove(committed)
            replaceWorkspaceSession(moved)
            workspaceTiles = tiles
            runtimeStore.runtime(for: moved.id)?.applyReplacementDescriptor(moved)
            runtimeStore.invalidateStoppedLaunch(moved.id)
        }
    }
}
