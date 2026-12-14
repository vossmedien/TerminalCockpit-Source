import CoreDomain
import Foundation

/// One read that never returned held `isEvaluating` and with it every queued chat, external
/// orchestrator messages included: 16 minutes on 31.10.2026 (no coordinator process, message in
/// `sending`, intake in `assessing`). The loops read through this limit, so such a session is one
/// session's runtime failure; no new read starts until every abandoned one has returned.
extension OrchestrationController {
    nonisolated static let snapshotReadLimit: Duration = .seconds(45)

    @MainActor private final class SnapshotRead {
        let started = ContinuousClock.now
        var finished = false
        var abandoned = false
    }

    private enum SnapshotReadOutcome: Sendable {
        case read(Result<OrchestrationRuntimeSnapshot, any Error>)
        case expired
    }

    func boundedSnapshot(
        for context: OrchestrationSessionContext, limit: Duration = OrchestrationController.snapshotReadLimit,
    ) async throws -> OrchestrationRuntimeSnapshot {
        let identity = context.identity
        guard overdueSnapshotReads[identity] == nil else { throw OrchestrationError.unavailable }
        let tracked = SnapshotRead()
        let pair = AsyncStream<SnapshotReadOutcome>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let read = startSnapshotRead(context, tracked: tracked, outcomes: pair.continuation)
        let deadline = startSnapshotDeadline(limit, identity: identity, tracked: tracked, outcomes: pair.continuation)
        defer { deadline.cancel() }
        let outcome: SnapshotReadOutcome? = await withTaskCancellationHandler {
            for await outcome in pair.stream {
                return outcome
            }
            return nil
        } onCancel: {
            read.cancel()
        }
        switch outcome {
        case let .read(result): return try result.get()
        case .expired:
            read.cancel()
            OrchestrationLog.logger.error(
                "snapshot read overdue for session \(identity.sessionID.rawValue, privacy: .public)",
            )
            throw OrchestrationError.unavailable
        case nil:
            // A cancelled caller leaves too, but a runtime that ignores the cancel still holds its read.
            abandonSnapshotRead(tracked, identity: identity)
            throw CancellationError()
        }
    }

    private func startSnapshotRead(
        _ context: OrchestrationSessionContext, tracked: SnapshotRead,
        outcomes: AsyncStream<SnapshotReadOutcome>.Continuation,
    ) -> Task<Void, Never> {
        Task { [weak self, runtime] in
            let result: Result<OrchestrationRuntimeSnapshot, any Error>
            do {
                result = try await .success(runtime.snapshot(for: context))
            } catch {
                result = .failure(error)
            }
            tracked.finished = true
            outcomes.yield(.read(result))
            outcomes.finish()
            self?.settleSnapshotRead(tracked, identity: context.identity)
        }
    }

    private func startSnapshotDeadline(
        _ limit: Duration, identity: OrchestrationSessionIdentity, tracked: SnapshotRead,
        outcomes: AsyncStream<SnapshotReadOutcome>.Continuation,
    ) -> Task<Void, Never> {
        Task { [weak self] in
            guard await (try? Task.sleep(for: limit)) != nil, !tracked.finished else { return }
            self?.abandonSnapshotRead(tracked, identity: identity)
            outcomes.yield(.expired)
            outcomes.finish()
        }
    }

    private func abandonSnapshotRead(_ tracked: SnapshotRead, identity: OrchestrationSessionIdentity) {
        guard !tracked.finished, !tracked.abandoned else { return }
        tracked.abandoned = true
        overdueSnapshotReads[identity, default: 0] += 1
    }

    private func settleSnapshotRead(_ tracked: SnapshotRead, identity: OrchestrationSessionIdentity) {
        guard tracked.abandoned else { return }
        let outstanding = (overdueSnapshotReads[identity] ?? 1) - 1
        overdueSnapshotReads[identity] = outstanding > 0 ? outstanding : nil
        let seconds = tracked.started.duration(to: .now).components.seconds
        guard seconds > 0 else { return }
        OrchestrationLog.logger.notice(
            "overdue read of session \(identity.sessionID.rawValue, privacy: .public) returned after \(seconds)s",
        )
    }
}
