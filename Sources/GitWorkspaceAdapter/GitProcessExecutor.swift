import Darwin
import Foundation
import ProjectFeature

/// One bounded, cancellable argv-based Git boundary for worktree and review operations.
public struct GitProcessExecutor: GitCommandExecuting {
    public init() {}

    public func execute(_ request: GitCommandRequest) async throws -> GitCommandResult {
        guard request.directory.isFileURL, request.timeout.isFinite,
              (0.01 ... 300).contains(request.timeout), (1 ... 4_194_304).contains(request.outputLimit),
              !request.arguments.isEmpty, request.arguments.allSatisfy({ !$0.contains("\0") }) else {
            throw GitExecutionError.invalidRequest
        }
        let operation = GitProcessOperation(request: request)
        try Task.checkCancellation()
        let task = Task.detached(priority: .utility) { try await operation.run() }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            operation.cancel()
            task.cancel()
        }
    }
}

private final class GitProcessOperation: @unchecked Sendable {
    private let request: GitCommandRequest
    private let process = Process()
    private let lock = NSLock()
    private var cancelled = false
    private var exited = false
    private var waitResolved = false
    private var waitContinuation: CheckedContinuation<Bool, Never>?

    init(request: GitCommandRequest) {
        self.request = request
    }

    func cancel() {
        let continuation: CheckedContinuation<Bool, Never>? = lock.withLock {
            cancelled = true
            guard !waitResolved, let pending = waitContinuation else { return nil }
            waitResolved = true
            waitContinuation = nil
            return pending
        }
        continuation?.resume(returning: false)
    }

    func run() async throws -> GitCommandResult {
        let stdout = Pipe()
        let stderr = Pipe()
        configure(stdout: stdout, stderr: stderr)
        process.terminationHandler = { [weak self] _ in
            self?.markExited()
        }
        try Task.checkCancellation()
        try await request.authorizeAsyncLaunch?()
        try Task.checkCancellation()
        do {
            try lock.withLock {
                guard !cancelled else { throw CancellationError() }
                try request.authorizeLaunch?()
                do { try process.run() }
                catch { throw GitExecutionError.unavailable }
            }
        } catch {
            stdout.closeBothEnds()
            stderr.closeBothEnds()
            throw error
        }
        let out = GitOutputCollector(handle: stdout.fileHandleForReading, limit: request.outputLimit)
        let err = GitOutputCollector(handle: stderr.fileHandleForReading, limit: request.outputLimit)
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()
        guard await waitForExit() else {
            await terminate()
            throw GitExecutionError.interrupted(mayHaveChangedRepository: request.changesRepository)
        }
        guard let output = out.result(), let errors = err.result() else {
            throw GitExecutionError.incompleteOutput
        }
        return GitCommandResult(
            status: process.terminationStatus, stdout: output.data, stderr: errors.data,
            stdoutTruncated: output.truncated, stderrTruncated: errors.truncated,
        )
    }

    private func markExited() {
        let continuation: CheckedContinuation<Bool, Never>? = lock.withLock {
            exited = true
            guard !waitResolved, let pending = waitContinuation else { return nil }
            waitResolved = true
            waitContinuation = nil
            return pending
        }
        continuation?.resume(returning: true)
    }

    private func timeoutWait() {
        let continuation: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard !waitResolved, let pending = waitContinuation else { return nil }
            waitResolved = true
            waitContinuation = nil
            return pending
        }
        continuation?.resume(returning: false)
    }

    private func configure(stdout: Pipe, stderr: Pipe) {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--no-optional-locks", "-C", request.directory.path] + request.arguments
        var environment = ProcessInfo.processInfo.environment
        // A shell's Git overrides must not redirect a request away from its selected checkout.
        let bindings = Set([
            "GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
            "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_SHALLOW_FILE", "GIT_CONFIG", "GIT_CONFIG_COUNT",
            "GIT_CONFIG_PARAMETERS", "GIT_EXTERNAL_DIFF",
        ])
        for key in environment.keys where bindings.contains(key)
            || key.hasPrefix("GIT_CONFIG_KEY_") || key.hasPrefix("GIT_CONFIG_VALUE_") {
            environment[key] = nil
        }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_PAGER"] = "cat"
        environment["GIT_EDITOR"] = "/usr/bin/false"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
    }

    private func waitForExit() async -> Bool {
        let timeoutTask = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(self?.request.timeout ?? 0))
            guard !Task.isCancelled else { return }
            self?.timeoutWait()
        }
        defer { timeoutTask.cancel() }
        return await withCheckedContinuation { continuation in
            let immediate: Bool? = lock.withLock {
                if exited {
                    waitResolved = true
                    return true
                }
                if cancelled {
                    waitResolved = true
                    return false
                }
                waitContinuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
    }

    private func terminate() async {
        guard process.isRunning else { return }
        process.terminate()
        if await awaitTermination(within: .milliseconds(250)) {
            return
        }
        // A child remains ours until Foundation receives/reaps its termination.
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            _ = await awaitTermination(within: .seconds(1))
        }
    }

    private func awaitTermination(within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if lock.withLock({ exited }) || !process.isRunning {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return lock.withLock { exited } || !process.isRunning
    }
}

extension Pipe {
    /// For a command that never started. Its pipes are still whole, and a failed start leaves them in
    /// the autorelease pool of the calling thread, four descriptors per attempt until that thread
    /// idles (TC#120). Safe on a pipe that came back without handles.
    func closeBothEnds() {
        try? fileHandleForReading.close()
        try? fileHandleForWriting.close()
    }
}
