import Darwin
import Foundation

/// One short external command with a hard deadline whose output is read *while* it runs.
///
/// A pipe holds only 64 KB. A command with more output — `/bin/ps -axo pid=,ppid=,command=` prints
/// about 500 KB on a real machine — blocks on a full pipe, so a reader that starts only after the
/// process ended waits for a process that waits for the reader. Draining in a background thread and
/// evaluating after the end (or after the deadline) is the only order that cannot deadlock.
///
/// A call counts as successful only when the command exited with status 0 *and* its whole output was
/// read. Callers that decide anything from the output treat `nil` as "no answer" (never as empty).
enum BoundedProcessRunner {
    struct Outcome: Equatable, Sendable {
        let status: Int32
        /// Nil when the bytes are not UTF-8; the status still says whether the command ran. For callers
        /// whose decision rests on the exact answer (`OpenCodeServiceCommand.state`: unreadable = running).
        let text: String?
        /// The same bytes with every invalid sequence replaced by U+FFFD. Only for listings in which one
        /// foreign line must not void the rest: `ps -axo command=` shows any process's arguments, and one
        /// Latin-1 byte (3.11.2026: a shell with „überschritten“) made the whole process table nil.
        let lossyText: String
    }

    /// Runs the command within `deadline` (and at most `commandTimeout`) and drains its output the
    /// whole time. Nil when it did not start, overran its deadline, or its output could not be read.
    static func run(
        _ executable: URL, _ arguments: [String], environment: [String: String]? = nil,
        directory: URL? = nil, deadline: Date, commandTimeout: TimeInterval = 2,
    ) -> Outcome? {
        guard Date() < deadline, let running = start(
            executable, arguments, environment: environment, directory: directory,
        ) else { return nil }
        let overran = waitForExit(running.process, until: min(deadline, Date().addingTimeInterval(commandTimeout)))
        if overran {
            stop(running.process)
        }
        running.process.waitUntilExit()
        waitForReader(running.collected)
        return outcome(status: running.process.terminationStatus, overran: overran, collected: running.collected)
    }

    /// The one rule about what a finished call may return: nothing for an overrun or a broken read,
    /// otherwise the status with its text. Internal so the rare read failure is testable.
    static func outcome(status: Int32, overran: Bool, collected: CollectedOutput) -> Outcome? {
        guard !overran, collected.isFinished, !collected.failed else { return nil }
        let bytes = collected.value
        // Replacing invalid bytes is the point of `lossyText`; `text` keeps the failable conversion.
        // swiftlint:disable:next optional_data_string_conversion
        let lossy = String(decoding: bytes, as: UTF8.self)
        return Outcome(status: status, text: String(bytes: bytes, encoding: .utf8), lossyText: lossy)
    }

    private struct Running {
        let process: Process
        let collected: CollectedOutput
    }

    private static func start(
        _ executable: URL, _ arguments: [String], environment: [String: String]?, directory: URL?,
    ) -> Running? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        process.currentDirectoryURL = directory
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let collected = CollectedOutput()
        // `readToEnd` keeps the pipe empty and ends at EOF. It may only start once the process really
        // runs; a failed start would leave it waiting for a descriptor that never closes.
        // The read end is closed at EOF, before the result is announced, not with the last reference:
        // the caller's autorelease pool keeps the pipe until its thread idles, one descriptor per
        // command in a busy loop (TC#120).
        let reader = Thread {
            let handle = pipe.fileHandleForReading
            do {
                let data = try handle.readToEnd() ?? Data()
                try? handle.close()
                collected.append(data)
                collected.finish()
            } catch {
                try? handle.close()
                collected.fail()
            }
        }
        guard (try? process.run()) != nil else {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            return nil
        }
        reader.start()
        return Running(process: process, collected: collected)
    }

    /// True when the command was still running at the deadline.
    private static func waitForExit(_ process: Process, until end: Date) -> Bool {
        while process.isRunning, Date() < end {
            usleep(20000)
        }
        return process.isRunning
    }

    private static func stop(_ process: Process) {
        process.terminate()
        usleep(200_000)
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    /// The pipe reaches EOF with the process; a descendant holding the descriptor keeps it open.
    /// Ceiling: such a descendant makes this call yield nil, never a partial answer.
    private static func waitForReader(_ collected: CollectedOutput) {
        let end = Date().addingTimeInterval(0.5)
        while !collected.isFinished, Date() < end {
            usleep(10000)
        }
    }
}

/// The output a reader thread collects, guarded for the polling caller.
final class CollectedOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    private var done = false
    private var broken = false

    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(data)
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        done = true
    }

    /// A read error in the middle of the stream: the bytes seen so far are not the command's answer.
    func fail() {
        lock.lock()
        defer { lock.unlock() }
        broken = true
        done = true
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return done
    }

    var failed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return broken
    }

    var value: Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
