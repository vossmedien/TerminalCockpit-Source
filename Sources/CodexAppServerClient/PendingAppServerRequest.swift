import CodexAppServerProtocol
import Foundation

final class PendingAppServerResponse: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<JSONValue, any Error>?
    private var continuation: CheckedContinuation<JSONValue, any Error>?

    func value() async throws -> JSONValue {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func resolve(_ result: Result<JSONValue, any Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

struct PendingAppServerRequest {
    let method: String
    let response: PendingAppServerResponse
    let timeout: Task<Void, Never>
}
