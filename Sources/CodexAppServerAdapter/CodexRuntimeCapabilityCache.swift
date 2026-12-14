import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import Foundation

actor CodexRuntimeCapabilityCache {
    typealias Detector = @Sendable (URL, CodexExecutableIdentity) async throws -> CodexCapabilityReport

    private struct Key: Equatable, Sendable {
        let account: CodexAccountDescriptor
        let executable: URL
        let identity: CodexExecutableIdentity
    }

    private struct Pending: Sendable {
        let id: UUID
        let key: Key
        let task: Task<SessionRuntimeCapabilitySnapshot, Error>
    }

    private var cached: (key: Key, snapshot: SessionRuntimeCapabilitySnapshot)?
    private var pending: Pending?
    private let detector: Detector

    init(detector: @escaping Detector = { executable, identity in
        try await CodexCapabilityDetector.detect(
            executableURL: executable, expectedExecutableIdentity: identity,
        )
    }) {
        self.detector = detector
    }

    func snapshot(account: CodexAccountDescriptor, executable: URL) async throws -> SessionRuntimeCapabilitySnapshot {
        let key = try Key(
            account: account, executable: executable.standardizedFileURL,
            identity: CodexExecutableIdentity.capture(executable),
        )
        if let cached, cached.key == key {
            try key.identity.validate(executable)
            return cached.snapshot
        }
        let request: Pending
        if let pending, pending.key == key {
            request = pending
        } else {
            pending?.task.cancel()
            let detector = detector
            let task = Task {
                let report = try await detector(key.executable, key.identity)
                try Task.checkCancellation()
                try key.identity.validate(key.executable)
                return CodexRuntimeCapabilityProjection.snapshot(
                    account: key.account, executable: key.executable, identity: key.identity, report: report,
                )
            }
            request = Pending(id: UUID(), key: key, task: task)
            pending = request
        }
        return try await install(request)
    }

    private func install(_ request: Pending) async throws -> SessionRuntimeCapabilitySnapshot {
        let snapshot: SessionRuntimeCapabilitySnapshot
        do { snapshot = try await request.task.value }
        catch {
            if pending?.id == request.id {
                pending = nil
            }
            throw error
        }
        try Task.checkCancellation()
        try request.key.identity.validate(request.key.executable)
        if let cached, cached.key == request.key {
            return cached.snapshot
        }
        guard pending?.id == request.id else { throw CancellationError() }
        cached = (request.key, snapshot)
        pending = nil
        return snapshot
    }
}
