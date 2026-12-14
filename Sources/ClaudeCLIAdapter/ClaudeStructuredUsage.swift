import Darwin
import Foundation

/// Plan usage read through Claude Code's structured control channel (`get_usage`, no model call)
/// instead of the human `/usage` text. Any failure returns nil so the caller falls back to the text.
enum ClaudeStructuredUsage {
    private static let requestID = "cockpit-usage"

    /// Maps the `control_response` line of `get_usage` into a snapshot; nil unless it succeeded.
    static func snapshot(fromLine line: Data, capturedAt: Date) -> ClaudeUsageSnapshot? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              object["type"] as? String == "control_response",
              let envelope = object["response"] as? [String: Any],
              envelope["subtype"] as? String == "success", envelope["request_id"] as? String == requestID,
              let body = envelope["response"] as? [String: Any],
              body["rate_limits_available"] as? Bool != false,
              let limits = body["rate_limits"] as? [String: Any]
        else { return nil }
        var weeks: [String: ClaudeUsageSnapshot.Window] = [:]
        for entry in limits["model_scoped"] as? [[String: Any]] ?? [] {
            if let name = entry["display_name"] as? String, !name.isEmpty,
               let window = window(entry["utilization"], entry["resets_at"]) {
                weeks[name] = window
            }
        }
        for entry in limits["limits"] as? [[String: Any]] ?? [] where entry["kind"] as? String == "weekly_scoped" {
            let scope = entry["scope"] as? [String: Any]
            if let name = (scope?["model"] as? [String: Any])?["display_name"] as? String,
               !name.isEmpty, weeks[name] == nil,
               let window = window(entry["percent"], entry["resets_at"]) {
                weeks[name] = window
            }
        }
        let fiveHour = window(limits["five_hour"])
        let sevenDay = window(limits["seven_day"])
        guard fiveHour != nil || sevenDay != nil || !weeks.isEmpty else { return nil }
        return ClaudeUsageSnapshot(fiveHour: fiveHour, sevenDay: sevenDay, modelWeeks: weeks, capturedAt: capturedAt)
    }

    private static func window(_ value: Any?) -> ClaudeUsageSnapshot.Window? {
        guard let object = value as? [String: Any] else { return nil }
        return window(object["utilization"], object["resets_at"])
    }

    private static func window(_ used: Any?, _ reset: Any?) -> ClaudeUsageSnapshot.Window? {
        guard let used = (used as? NSNumber)?.doubleValue, used.isFinite, (0 ... 100).contains(used) else { return nil }
        return .init(
            usedPercent: used,
            resetsAt: (reset as? String).flatMap { ClaudeTranscriptDate.parse($0, allowsWholeSeconds: true) },
        )
    }

    /// The signed-in account of a configuration directory (`oauthAccount` of its `.claude.json`);
    /// compared before and after a read to catch an account switch in between.
    static func accountIdentity(configurationDirectory: URL?) -> String? {
        let file = configurationDirectory.map { $0.appending(path: ".claude.json") }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude.json")
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = object["oauthAccount"] as? [String: Any]
        else { return nil }
        return (account["accountUuid"] as? String) ?? (account["emailAddress"] as? String)
    }

    /// Ceiling: one short-lived `claude` process per account and read (about a second); a persistent
    /// engine would save the start-up but must then follow account switches itself.
    static func read(
        configurationDirectory: URL?, environment: [String: String], timeout: TimeInterval = 30,
        executable: URL? = nil,
    ) async -> ClaudeUsageSnapshot? {
        let identity = accountIdentity(configurationDirectory: configurationDirectory)
        guard let line = await readLine(configurationDirectory, environment, timeout, executable),
              accountIdentity(configurationDirectory: configurationDirectory) == identity
        else { return nil }
        return snapshot(fromLine: line, capturedAt: Date())
    }

    private static func readLine(
        _ directory: URL?, _ environment: [String: String], _ timeout: TimeInterval, _ override: URL?,
    ) async -> Data? {
        await Task.detached(priority: .userInitiated) { () -> Data? in
            guard let executable = override ?? ClaudeExecutableLocator.locate(environment: environment)
            else { return nil }
            let process = Process()
            process.executableURL = executable
            process.arguments = [
                "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                "--no-session-persistence", "--settings", #"{"disableAllHooks":true}"#,
            ]
            var launch = ClaudeHostEnvironment.clean(environment)
            launch["CLAUDE_CONFIG_DIR"] = directory?.path
            process.environment = launch
            let input = Pipe(), output = Pipe(), reader = LineBuffer()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            let descriptor = input.fileHandleForWriting.fileDescriptor
            var launched = false
            defer {
                release(input, output, reader: reader, launched: launched)
                if process.isRunning {
                    process.terminate()
                }
            }
            output.fileHandleForReading.readabilityHandler = { reader.read($0) }
            guard hasHandles(input), hasHandles(output), (try? process.run()) != nil else { return nil }
            launched = true
            let request = #"{"type":"control_request","request_id":""# + requestID
                + #"","request":{"subtype":"get_usage","skip_behaviors":true}}"# + "\n"
            guard send(request, to: descriptor) else { return nil }
            let deadline = Date().addingTimeInterval(timeout)
            var found: Data?
            while found == nil, process.isRunning, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(100))
                found = reader.line(containing: requestID)
            }
            output.fileHandleForReading.readabilityHandler = nil
            return found ?? drainAfterExit(output, process: process, into: reader, marker: requestID)
        }.value
    }

    /// The caller owns the descriptor until this returns. Avoid Foundation's crashing
    /// FileHandle.write path; a CLI that exits early must yield an error, never SIGPIPE.
    static func send(_ text: String, to descriptor: Int32) -> Bool {
        guard fcntl(descriptor, F_SETNOSIGPIPE, 1) != -1 else { return false }
        return Data(text.utf8).withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return true }
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                if written < 0, errno == EINTR {
                    continue
                }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
    }
}

/// The last chunk may not have reached the handler before the exit; EOF also ends the last line.
private func drainAfterExit(_ output: Pipe, process: Process, into reader: LineBuffer, marker: String) -> Data? {
    if !process.isRunning {
        reader.drain(output.fileHandleForReading)
    }
    return reader.line(containing: marker)
}

/// The pipes close with the command, not with the last reference: an autorelease pool can keep that
/// until its thread idles (TC#120). A failed start leaves the child's ends open as well.
private func release(_ input: Pipe, _ output: Pipe, reader: LineBuffer, launched: Bool) {
    reader.close(output.fileHandleForReading)
    try? input.fileHandleForWriting.close()
    guard !launched else { return }
    try? input.fileHandleForReading.close()
    try? output.fileHandleForWriting.close()
}

/// Collects the output of the reader callback thread for the polling task. It also closes the read
/// end, at EOF or when the read ends; reads and the close share the lock, so a read never meets a
/// closed descriptor.
private final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var closed = false

    /// One readable event of the handler.
    func read(_ handle: FileHandle) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        let chunk = handle.availableData
        data.append(chunk)
        if chunk.isEmpty {
            closeLocked(handle)
        }
    }

    /// The rest up to EOF once the process exited; EOF also ends the last line.
    func drain(_ handle: FileHandle) {
        lock.lock()
        defer { lock.unlock() }
        if !closed {
            data.append(handle.readDataToEndOfFile())
            closeLocked(handle)
        }
        data.append(Data("\n".utf8))
    }

    func close(_ handle: FileHandle) {
        lock.lock()
        defer { lock.unlock() }
        if !closed {
            closeLocked(handle)
        }
    }

    private func closeLocked(_ handle: FileHandle) {
        closed = true
        handle.readabilityHandler = nil
        try? handle.close()
    }

    /// Only complete lines: a response split across reads must not count as a truncated answer.
    func line(containing marker: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let end = data.lastIndex(of: UInt8(ascii: "\n")) else { return nil }
        return data[..<end].split(separator: UInt8(ascii: "\n"))
            .first { String(bytes: $0, encoding: .utf8)?.contains(marker) == true }
            .map { Data($0) }
    }
}

/// False once the app has no descriptor left: `Pipe()` then comes back without handles, and
/// `write(contentsOf:)` on such a handle crashes inside Foundation instead of failing (TC#120).
private func hasHandles(_ pipe: Pipe) -> Bool {
    pipe.value(forKey: "fileHandleForReading") != nil && pipe.value(forKey: "fileHandleForWriting") != nil
}
