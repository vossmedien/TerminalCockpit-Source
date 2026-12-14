import Darwin
import Foundation
import OrchestrationFeature
import OSLog

/// Reads the standard output of one coordinator process. The turn ends with the process, not with the
/// pipe: a process that inherited the write end keeps the pipe open after the coordinator is gone. On
/// 31.10.2026 a terminal started after the restart held it; the read never returned, and the coordinator
/// stayed "busy" until the next restart.
enum CoordinatorProcessOutput {
    static let terminationGrace: Duration = .seconds(5)
    /// A descendant may keep writing into a pipe whose process is gone; only so much of it is read.
    static let drainAfterExit: DispatchTimeInterval = .seconds(2)

    static func observeExit(of process: Process) -> DispatchSemaphore {
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        return exited
    }

    static func read(
        _ pipe: Pipe, from process: Process, exited: DispatchSemaphore, timeout: Duration,
        grace: Duration = terminationGrace,
    ) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Data?.self) { group in
                group.addTask { await collect(pipe, exited: exited) }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    return nil
                }
                defer { group.cancelAll() }
                guard let first = try await group.next(), let data = first else {
                    // A timeout surfaces as "nicht verbunden"; only this line tells it from a refusal.
                    Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "orchestration").error(
                        "coordinator process gave no result within \(timeout, privacy: .public); terminated",
                    )
                    end(process, grace: grace)
                    throw OrchestrationError.unavailable
                }
                return data
            }
        } onCancel: {
            end(process, grace: grace)
        }
    }

    /// The task group waits for its reader, so the turn only ends once the process has. The group
    /// covers what the process started, as `terminate()` does.
    static func end(_ process: Process, grace: Duration = terminationGrace) {
        guard process.isRunning else { return }
        process.terminate()
        let identifier = process.processIdentifier
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: grace)
            if process.isRunning {
                killpg(identifier, SIGKILL)
            }
        }
    }

    private static func collect(_ pipe: Pipe, exited: DispatchSemaphore) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: drain(pipe.fileHandleForReading.fileDescriptor, exited: exited))
            }
        }
    }

    /// Until end of file or, once the process has ended, until nothing more waits in the pipe. Observes
    /// the exit in both cases: the caller reads the termination status.
    private static func drain(_ descriptor: Int32, exited: DispatchSemaphore) -> Data {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65536), deadline: DispatchTime?
        var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        while deadline.map({ DispatchTime.now() < $0 }) ?? true {
            if deadline == nil, exited.wait(timeout: .now()) == .success {
                deadline = .now() + drainAfterExit
            }
            let ready = poll(&request, 1, deadline == nil ? 200 : 0)
            if ready == 0 {
                if deadline != nil {
                    break
                }
                continue
            }
            let count = ready > 0 ? Darwin.read(descriptor, &buffer, buffer.count) : -1
            if count > 0 {
                data.append(contentsOf: buffer[..<count])
            } else if count == 0 || errno != EINTR {
                break
            }
        }
        if deadline == nil {
            exited.wait()
        }
        return data
    }
}
