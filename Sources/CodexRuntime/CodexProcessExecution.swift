import Darwin
import Foundation

final class CodexProcessExecution: @unchecked Sendable {
    private enum CompletionReason {
        case cancelled
        case running
        case timedOut
    }

    private let process = Process()
    private let directory: URL
    private let stdoutURL: URL
    private let stderrURL: URL
    private let stdoutHandle: FileHandle
    private let stderrHandle: FileHandle
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CodexProcessOutput, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var forceKillTask: Task<Void, Never>?
    private var didFinish = false
    private var reason = CompletionReason.running

    init(executable: URL, arguments: [String], environment: [String: String]?) throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "terminal-cockpit-command-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        stdoutURL = directory.appending(path: "stdout")
        stderrURL = directory.appending(path: "stderr")
        FileManager.default.createFile(
            atPath: stdoutURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600],
        )
        FileManager.default.createFile(
            atPath: stderrURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600],
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stdoutURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stderrURL.path)
        stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
        stderrHandle = try FileHandle(forWritingTo: stderrURL)
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle
    }

    func run(timeout: Duration) async throws -> CodexProcessOutput {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                install(continuation: continuation, timeout: timeout)
            }
        } onCancel: {
            cancel()
        }
    }
}

private extension CodexProcessExecution {
    func install(
        continuation: CheckedContinuation<CodexProcessOutput, Error>,
        timeout: Duration,
    ) {
        let shouldStart = lock.withLock {
            self.continuation = continuation
            return reason == .running
        }
        guard shouldStart else {
            finish(error: CancellationError())
            return
        }
        process.terminationHandler = { [weak self] process in
            self?.finish(status: process.terminationStatus)
        }
        do {
            try process.run()
            let shouldTerminate = lock.withLock { reason != .running }
            if shouldTerminate {
                terminateAndEscalate()
            } else {
                scheduleTimeout(timeout)
            }
        } catch {
            finish(error: error)
        }
    }

    func scheduleTimeout(_ duration: Duration) {
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            self?.timeOut()
        }
        let shouldCancel = lock.withLock {
            timeoutTask = task
            return didFinish
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func timeOut() {
        let shouldTerminate = lock.withLock {
            guard !didFinish else { return false }
            reason = .timedOut
            return true
        }
        guard shouldTerminate else { return }
        terminateAndEscalate()
    }

    func cancel() {
        let shouldTerminate = lock.withLock {
            guard !didFinish else { return false }
            reason = .cancelled
            return true
        }
        guard shouldTerminate, process.isRunning else { return }
        terminateAndEscalate()
    }

    func terminateAndEscalate() {
        guard process.isRunning else { return }
        process.terminate()
        let identifier = process.processIdentifier
        let task = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, process.isRunning else { return }
            kill(identifier, SIGKILL)
        }
        let shouldCancel = lock.withLock {
            forceKillTask = task
            return didFinish
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func finish(status: Int32) {
        let completion = takeCompletion()
        guard let completion else { return }
        closeHandles()
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            switch completion.reason {
            case .cancelled: throw CancellationError()
            case .timedOut: throw CodexProcessError.timedOut
            case .running: break
            }
            try completion.continuation.resume(
                returning: CodexProcessOutput(
                    status: status,
                    stdout: boundedData(at: stdoutURL),
                    stderr: boundedData(at: stderrURL),
                ),
            )
        } catch {
            completion.continuation.resume(throwing: error)
        }
    }

    func finish(error: Error) {
        guard let completion = takeCompletion() else { return }
        closeHandles()
        try? FileManager.default.removeItem(at: directory)
        completion.continuation.resume(throwing: error)
    }

    private func takeCompletion()
        -> (continuation: CheckedContinuation<CodexProcessOutput, Error>, reason: CompletionReason)? {
        lock.withLock {
            guard !didFinish, let continuation else { return nil }
            didFinish = true
            timeoutTask?.cancel()
            forceKillTask?.cancel()
            return (continuation, reason)
        }
    }

    func closeHandles() {
        try? stdoutHandle.close()
        try? stderrHandle.close()
    }

    func boundedData(at url: URL) throws -> Data {
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
        guard size <= 1_048_576 else { throw CodexProcessError.outputTooLarge }
        return try Data(contentsOf: url)
    }
}
