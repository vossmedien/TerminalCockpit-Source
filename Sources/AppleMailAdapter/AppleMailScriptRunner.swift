import Foundation
import MailboxFeature

/// Internal seam for focused adapter tests. Production calls `/usr/bin/osascript` only.
public protocol AppleMailScriptRunning: Sendable {
    func run(script: String, arguments: [Data]) async throws -> Data
}

public final class AppleMailScriptRunner: AppleMailScriptRunning, @unchecked Sendable {
    private static let maximumOutputBytes = 4_000_000
    private static let maximumErrorBytes = 8000
    private static let timeout: TimeInterval = 8

    public init() {}

    public func run(script: String, arguments: [Data]) async throws -> Data {
        let request = AppleMailScriptRequest()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try Self.execute(script, arguments, request) })
                }
            }
        } onCancel: {
            request.cancel()
        }
    }

    private static func execute(
        _ script: String,
        _ arguments: [Data],
        _ request: AppleMailScriptRequest,
    ) throws -> Data {
        guard !request.isCancelled else { throw MailboxReadError.cancelled }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        let encodedArguments = try arguments.map { data -> String in
            guard let value = String(bytes: data, encoding: .utf8) else { throw MailboxReadError.malformedResponse }
            return value
        }
        process.arguments = ["-l", "JavaScript", "-e", script, "--"] + encodedArguments
        process.standardInput = FileHandle.nullDevice
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output; process.standardError = errors
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        let stdout = BoundedStreamDrainer(output.fileHandleForReading, limit: maximumOutputBytes)
        let stderr = BoundedStreamDrainer(errors.fileHandleForReading, limit: maximumErrorBytes)
        guard request.install(process) else {
            process.terminate(); _ = exited.wait(timeout: .now() + 1)
            _ = stdout.finish(); _ = stderr.finish()
            throw MailboxReadError.cancelled
        }
        defer { request.finish(process) }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            request.cancel(); _ = exited.wait(timeout: .now() + 1)
            _ = stdout.finish(); _ = stderr.finish()
            throw MailboxReadError.timedOut
        }
        let data = stdout.finish()
        let errorText = String(bytes: stderr.finish().data, encoding: .utf8) ?? ""
        guard !request.isCancelled else { throw MailboxReadError.cancelled }
        guard !data.exceededLimit else { throw MailboxReadError.malformedResponse }
        guard process.terminationStatus == 0 else { throw classify(errorText) }
        return data.data
    }

    private static func classify(_ text: String) -> MailboxReadError {
        let value = text.lowercased()
        if value.contains("not authorised") || value.contains("not authorized") || value.contains("-1743") {
            return .accessDenied
        }
        return .unavailable
    }
}

private final class AppleMailScriptRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func install(_ candidate: Process) -> Bool {
        lock.withLock { guard !cancelled else { return false }; process = candidate; return true }
    }

    func cancel() {
        lock.withLock { cancelled = true; process?.terminate() }
    }

    func finish(_ candidate: Process) {
        lock.withLock {
            if process === candidate {
                process = nil
            }
        }
    }
}

private final class BoundedStreamDrainer: @unchecked Sendable {
    private let lock = NSLock()
    private let complete = DispatchSemaphore(value: 0)
    private var bytes = Data()
    private var exceeded = false

    init(_ handle: FileHandle, limit: Int) {
        DispatchQueue.global(qos: .utility).async { [self] in
            defer { complete.signal() }
            while true {
                do {
                    guard let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty else { break }
                    lock.withLock {
                        guard !exceeded else { return }
                        guard bytes.count + chunk.count <= limit else { exceeded = true; return }
                        bytes.append(chunk)
                    }
                } catch { break }
            }
        }
    }

    func finish() -> (data: Data, exceededLimit: Bool) {
        _ = complete.wait(timeout: .now() + 1)
        return lock.withLock { (bytes, exceeded) }
    }
}
