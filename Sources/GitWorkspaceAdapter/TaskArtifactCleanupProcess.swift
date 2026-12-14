import CockpitInboxFeature
import Darwin
import Foundation
import ProjectFeature

/// Bounded platform-tool boundary for this task's probes and exact SSH cleanup only.
enum TaskArtifactCleanupProcess {
    static func run(
        _ executable: String, _ arguments: [String], timeout: TimeInterval = 90,
        authorize: @escaping TaskArtifactCleanupAuthorization = {},
    ) async throws -> GitCommandResult {
        let operation = Operation(executable: executable, arguments: arguments, timeout: timeout)
        let task = Task.detached(priority: .utility) {
            try await authorize()
            return try operation.run()
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: {
            operation.cancel(); task.cancel()
        }
    }

    /// Internal for the descriptor test: `run` is the one synchronous entry of this boundary.
    final class Operation: @unchecked Sendable {
        private let process = Process()
        private let lock = NSLock()
        private let timeout: TimeInterval
        private var cancelled = false

        init(executable: String, arguments: [String], timeout: TimeInterval) {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            self.timeout = timeout.isFinite ? timeout : 90
        }

        func cancel() {
            lock.withLock { cancelled = true }
        }

        func run() throws -> GitCommandResult {
            let stdout = Pipe(), stderr = Pipe(), exited = DispatchSemaphore(value: 0)
            process.standardOutput = stdout; process.standardError = stderr
            process.terminationHandler = { _ in exited.signal() }
            do {
                try lock.withLock {
                    guard !cancelled else { throw CancellationError() }
                    try process.run()
                }
            } catch {
                stdout.closeBothEnds(); stderr.closeBothEnds()
                throw error
            }
            let output = GitOutputCollector(handle: stdout.fileHandleForReading, limit: 1_048_576)
            let errors = GitOutputCollector(handle: stderr.fileHandleForReading, limit: 65536)
            try? stdout.fileHandleForWriting.close(); try? stderr.fileHandleForWriting.close()
            let start = DispatchTime.now().uptimeNanoseconds
            while exited.wait(timeout: .now() + .milliseconds(50)) != .success {
                if lock.withLock({ cancelled })
                    || Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 > timeout {
                    if process.isRunning {
                        process.terminate()
                    }
                    if exited.wait(timeout: .now() + .seconds(1)) != .success, process.isRunning {
                        kill(process.processIdentifier, SIGKILL)
                        _ = exited.wait(timeout: .now() + .seconds(1))
                    }
                    throw TaskArtifactCleanupError.unknown
                }
            }
            guard let out = output.result(), let err = errors.result(), !out.truncated, !err.truncated else {
                throw TaskArtifactCleanupError.unknown
            }
            return .init(
                status: process.terminationStatus, stdout: out.data, stderr: err.data,
                stdoutTruncated: false, stderrTruncated: false,
            )
        }
    }
}
