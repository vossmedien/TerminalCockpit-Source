import Foundation
import VoiceConversationFeature

/// Keychain calls cannot be interrupted. Keep at most one worker and detach its late result
/// from the cancelled/timed-out caller; never queue another write behind an unknown outcome.
final class VoiceCredentialAccess: @unchecked Sendable {
    enum Value: Sendable { case key(String?), flag(Bool) }
    typealias CheckCancellation = @Sendable () throws -> Void

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Value, Error>
        let timeout: Task<Void, Never>
    }

    private let queue = DispatchQueue(label: "de.exampleorg.TerminalCockpit.voice-credential", qos: .utility)
    private let lock = NSLock()
    private var inFlight: UUID?
    private var waiter: Waiter?

    func perform(
        timeout: Duration = .seconds(2), operation: @escaping @Sendable (CheckCancellation) throws -> Value,
    ) async throws -> Value {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                begin(id, continuation: continuation, timeout: timeout, operation: operation)
            }
        } onCancel: {
            self.expire(id, error: CancellationError())
        }
    }

    private func begin(
        _ id: UUID, continuation: CheckedContinuation<Value, Error>, timeout: Duration,
        operation: @escaping @Sendable (CheckCancellation) throws -> Value,
    ) {
        lock.lock()
        guard !Task.isCancelled, inFlight == nil else {
            lock.unlock()
            continuation.resume(throwing: Task.isCancelled
                ? CancellationError() : VoiceConversationFailure.credentialUnavailable)
            return
        }
        inFlight = id
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.expire(id, error: VoiceConversationFailure.credentialUnavailable)
        }
        waiter = Waiter(id: id, continuation: continuation, timeout: timer)
        queue.async { [self] in
            // Cancellation before the worker starts must not start a mutation.
            let check: CheckCancellation = { [self] in
                guard lock.withLock({ waiter?.id == id }) else { throw CancellationError() }
            }
            let result = Result {
                try check()
                return try operation(check)
            }
            complete(id, result: result)
        }
        lock.unlock()
    }

    private func expire(_ id: UUID, error: Error) {
        let current = lock.withLock {
            guard waiter?.id == id else { return nil as Waiter? }
            let current = waiter
            waiter = nil
            return current
        }
        current?.timeout.cancel()
        current?.continuation.resume(throwing: error)
    }

    private func complete(_ id: UUID, result: Result<Value, Error>) {
        let current = lock.withLock {
            guard inFlight == id else { return nil as Waiter? }
            inFlight = nil
            let current = waiter
            waiter = nil
            return current
        }
        current?.timeout.cancel()
        current?.continuation.resume(with: result)
    }
}
