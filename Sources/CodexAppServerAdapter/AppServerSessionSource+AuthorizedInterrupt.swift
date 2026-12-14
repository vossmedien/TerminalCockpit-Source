import CodexAppServerClient
import Foundation

public extension AppServerSessionSource {
    func interruptActiveTurn(
        threadID: String, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        guard !connectionIsStopping, let original = client else { throw CancellationError() }
        let generation = connectionGeneration
        let check: @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            try await requireInterruptConnection(original, generation: generation)
            try await authorize()
            try await requireInterruptConnection(original, generation: generation)
        }
        try await check()
        let interrupted = try await original.interruptActiveTurn(threadID: threadID, authorize: check)
        try await check()
        return interrupted
    }

    private func requireInterruptConnection(_ original: CodexAppServerClient, generation: Int) throws {
        try Task.checkCancellation()
        guard !connectionIsStopping, connectionGeneration == generation, client === original
        else { throw CancellationError() }
    }
}
