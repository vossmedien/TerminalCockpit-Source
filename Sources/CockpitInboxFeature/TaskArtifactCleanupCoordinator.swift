import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

public typealias TaskArtifactCleanupAuthorization = @Sendable () async throws -> Void

public struct TaskArtifactCleanupEffect: Sendable {
    public let phase: TaskArtifactCleanupPhase
    public let detail: String
    public let space: TaskArtifactCleanupSpace?

    public init(_ phase: TaskArtifactCleanupPhase, detail: String, space: TaskArtifactCleanupSpace? = nil) {
        self.phase = phase; self.detail = detail; self.space = space
    }
}

/// The adapter owns Git, process, filesystem and SSH work. Authorization belongs to the existing app.
public protocol TaskArtifactCleanupExecuting: Sendable {
    func execute(
        _ artifact: TaskArtifactCleanupArtifact, manifest: TaskArtifactCleanupManifest,
        registeredAt: TimeInterval, reconcileOnly: Bool,
        authorize: @escaping TaskArtifactCleanupAuthorization,
    ) async -> TaskArtifactCleanupEffect
}

/// Bounded work on registered original-task receipts, invoked by the existing lifecycle slot.
public actor TaskArtifactCleanupCoordinator {
    private let journal: TaskArtifactCleanupJournal
    private let executor: any TaskArtifactCleanupExecuting
    private var running = Set<UUID>()
    private var handled: [UUID: UInt64] = [:]

    public init(journal: TaskArtifactCleanupJournal, executor: any TaskArtifactCleanupExecuting) {
        self.journal = journal; self.executor = executor
    }

    public func pending() throws -> [TaskArtifactCleanupReceipt] {
        try journal.receipts().filter { $0.needsWork && handled[$0.manifest.id] != $0.revision }
    }

    public func hold(_ id: UUID, detail: String) throws -> TaskArtifactCleanupReceipt {
        let current = try journal.status(id)
        let receipt = try journal.update(id, revision: current.revision) { value in
            for index in value.objects.indices where value.objects[index].phase == .pending {
                value.objects[index].phase = .held
                value.objects[index].detail = detail
                value.objects[index].updatedAt = Date()
            }
        }
        handled[id] = receipt.revision
        return receipt
    }

    public func run(
        _ manifest: TaskArtifactCleanupManifest, authorize: @escaping TaskArtifactCleanupAuthorization,
    ) async throws -> TaskArtifactCleanupReceipt {
        guard running.insert(manifest.id).inserted else { throw TaskArtifactCleanupError.busy }
        defer { running.remove(manifest.id) }
        var receipt = try journal.status(manifest.id)
        guard receipt.manifest == manifest else { throw TaskArtifactCleanupError.conflict }
        try await authorize()
        // Keep the original CWD available to the native identity ports until every other object is settled.
        let order = receipt.objects.indices.filter { manifest.artifacts[$0].kind != .worktree }
            + receipt.objects.indices.filter { manifest.artifacts[$0].kind == .worktree }
        for index in order {
            let previous = receipt.objects[index].phase
            guard [.pending, .executing, .unknown].contains(previous) else { continue }
            try await authorize()
            let reconcile = previous != .pending
            receipt = try journal.update(manifest.id, revision: receipt.revision) {
                $0.objects[index].phase = reconcile ? .unknown : .executing
                $0.objects[index].detail = reconcile
                    ? "Unterbrochene Wirkung: ausschließlich tatsächliche Absenz prüfen."
                    : "Ursprüngliche Identität und Schutzgrenzen werden am Effekt erneut geprüft."
                $0.objects[index].updatedAt = Date()
            }
            let effect = await executor.execute(
                manifest.artifacts[index], manifest: manifest, registeredAt: receipt.registeredAt,
                reconcileOnly: reconcile, authorize: authorize,
            )
            receipt = try journal.update(manifest.id, revision: receipt.revision) {
                let previous = TaskArtifactCleanupObjectHistory($0.objects[index])
                $0.objects[index].history.append(previous)
                $0.objects[index].phase = effect.phase
                $0.objects[index].detail = effect.detail
                $0.objects[index].space = effect.space
                $0.objects[index].updatedAt = Date()
            }
        }
        handled[manifest.id] = receipt.revision
        return receipt
    }
}
