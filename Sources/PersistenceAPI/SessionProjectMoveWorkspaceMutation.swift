import Foundation

/// Serializes workspace snapshots with a move's durable commit and in-memory publication.
public actor SessionProjectMoveWorkspaceMutation {
    public static let shared = SessionProjectMoveWorkspaceMutation()

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private var holder: UUID?
    private var waiting: [Waiter] = []

    var waitingCount: Int {
        waiting.count
    }

    public init() {}

    /// Read snapshots inside the operation. Nested acquisition of this boundary is unsupported.
    public func withMutation<Value>(
        isolation _: isolated (any Actor)? = #isolation,
        _ operation: () async throws -> Value,
    ) async throws -> Value {
        let id = UUID()
        try await acquire(id)
        do {
            try Task.checkCancellation()
            let result = try await operation()
            await release(id)
            return result
        } catch {
            await release(id)
            throw error
        }
    }

    private func acquire(_ id: UUID) async throws {
        try Task.checkCancellation()
        if holder == nil {
            holder = id
            return
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting.append(Waiter(id: id, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiting(id) }
        }
    }

    private func cancelWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func release(_ id: UUID) {
        guard holder == id else { return }
        // One process-wide lane is deliberately conservative while saves replace whole snapshots.
        // Replace it with scoped mutations only when those writes no longer overlap.
        guard !waiting.isEmpty else {
            holder = nil
            return
        }
        let next = waiting.removeFirst()
        holder = next.id
        next.continuation.resume()
    }
}
