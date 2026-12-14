import CodexRuntime
import Darwin
import Foundation

enum SpikeE2EChildWorkingDirectoryError: Error, Equatable {
    case commandFailed
    case invalidOutput
    case nonCanonicalPath
    case unexpectedDirectory
}

enum SpikeE2EChildWorkingDirectoryVerifier {
    private static let executable = URL(filePath: "/usr/sbin/lsof")

    static func verify(
        processIdentifier: Int32,
        expectedDirectory: URL,
        executor: any CodexProcessExecuting = CodexProcessExecutor(),
    ) async throws {
        guard processIdentifier > 0 else {
            throw SpikeE2EChildWorkingDirectoryError.invalidOutput
        }
        let output = try await executor.run(
            executable: executable,
            arguments: ["-a", "-p", "\(processIdentifier)", "-d", "cwd", "-Fn"],
            environment: nil,
            timeout: .seconds(5),
        )
        guard output.status == 0 else {
            throw SpikeE2EChildWorkingDirectoryError.commandFailed
        }

        let observedPath = try parse(output.stdout, processIdentifier: processIdentifier)
        let expectedPath = try canonicalPath(expectedDirectory)
        let observedCanonicalPath = try canonicalPath(URL(filePath: observedPath, directoryHint: .isDirectory))
        guard observedPath == observedCanonicalPath else {
            throw SpikeE2EChildWorkingDirectoryError.nonCanonicalPath
        }
        guard observedCanonicalPath == expectedPath else {
            throw SpikeE2EChildWorkingDirectoryError.unexpectedDirectory
        }
    }

    static func parse(_ data: Data, processIdentifier: Int32) throws -> String {
        guard let output = String(data: data, encoding: .utf8) else {
            throw SpikeE2EChildWorkingDirectoryError.invalidOutput
        }
        let lines = output.split(whereSeparator: { $0.isNewline }).map(String.init)
        var isExpectedProcess = false
        var expectsName = false
        var paths: [String] = []

        for line in lines {
            if line.hasPrefix("p") {
                isExpectedProcess = line == "p\(processIdentifier)"
                expectsName = false
            } else if line == "fcwd" {
                expectsName = isExpectedProcess
            } else if line.hasPrefix("n"), isExpectedProcess, expectsName {
                paths.append(String(line.dropFirst()))
                expectsName = false
            }
        }
        guard paths.count == 1, let path = paths.first, path.hasPrefix("/"), !path.contains("\0") else {
            throw SpikeE2EChildWorkingDirectoryError.invalidOutput
        }
        return path
    }
}

private extension SpikeE2EChildWorkingDirectoryVerifier {
    static func canonicalPath(_ url: URL) throws -> String {
        guard url.isFileURL else {
            throw SpikeE2EChildWorkingDirectoryError.nonCanonicalPath
        }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let result = buffer.withUnsafeMutableBufferPointer { output in
            url.path.withCString { realpath($0, output.baseAddress) }
        }
        guard result != nil else {
            throw SpikeE2EChildWorkingDirectoryError.nonCanonicalPath
        }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        guard let path = String(bytes: bytes, encoding: .utf8) else {
            throw SpikeE2EChildWorkingDirectoryError.nonCanonicalPath
        }
        guard path == url.path else {
            throw SpikeE2EChildWorkingDirectoryError.nonCanonicalPath
        }
        return path
    }
}
