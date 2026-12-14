import CodexAppServerProtocol
import CodexRuntime
import Foundation

struct CodexCapabilityCommandRunner: Sendable {
    static let defaultMaximumSchemaBytes = 8 * 1024 * 1024

    let executableURL: URL
    let expectedExecutableIdentity: CodexExecutableIdentity?
    let processExecutor: any CodexProcessExecuting
    let maximumSchemaBytes: Int

    func detectVersion() async throws -> String {
        let result = try await run(
            arguments: ["--version"],
            timeout: .seconds(5),
            failure: .versionCommandFailed,
        )
        guard result.status == 0,
              let output = String(data: result.stdout, encoding: .utf8)
        else {
            throw CodexCapabilityDetector.DetectionFailure.versionCommandFailed
        }
        let version = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !version.isEmpty else {
            throw CodexCapabilityDetector.DetectionFailure.versionCommandFailed
        }
        return version
    }

    func generateSchema(
        root: URL,
        role: CodexCapabilityDetector.SchemaRole,
    ) async throws -> JSONValue {
        let directory = root.appending(path: role.rawValue, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw CodexCapabilityDetector.DetectionFailure.schemaGenerationFailed(role)
        }
        var arguments = ["app-server", "generate-json-schema"]
        if role == .experimental {
            arguments.append("--experimental")
        }
        arguments += ["--out", directory.path]

        let result = try await run(
            arguments: arguments,
            timeout: .seconds(15),
            failure: .schemaGenerationFailed(role),
        )
        guard result.status == 0 else {
            throw CodexCapabilityDetector.DetectionFailure.schemaGenerationFailed(role)
        }
        return try loadSchema(from: directory, role: role)
    }
}

private extension CodexCapabilityCommandRunner {
    func run(
        arguments: [String],
        timeout: Duration,
        failure: CodexCapabilityDetector.DetectionFailure,
    ) async throws -> CodexProcessOutput {
        try expectedExecutableIdentity?.validate(executableURL)
        let output: CodexProcessOutput
        do {
            output = try await processExecutor.run(
                executable: executableURL,
                arguments: arguments,
                environment: [:],
                timeout: timeout,
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw failure
        }
        try expectedExecutableIdentity?.validate(executableURL)
        return output
    }

    func loadSchema(
        from directory: URL,
        role: CodexCapabilityDetector.SchemaRole,
    ) throws -> JSONValue {
        let url = directory.appending(path: "codex_app_server_protocol.v2.schemas.json")
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw CodexCapabilityDetector.DetectionFailure.schemaReadFailed(role)
        }
        defer { try? handle.close() }

        let data: Data
        do {
            data = try handle.read(upToCount: maximumSchemaBytes + 1) ?? Data()
        } catch {
            throw CodexCapabilityDetector.DetectionFailure.schemaReadFailed(role)
        }
        guard data.count <= maximumSchemaBytes else {
            throw CodexCapabilityDetector.DetectionFailure.schemaTooLarge(role)
        }
        do {
            let schema = try JSONDecoder().decode(JSONValue.self, from: data)
            return addingServerRequests(
                to: schema,
                directory: directory,
                remainingBytes: maximumSchemaBytes - data.count,
            )
        } catch {
            throw CodexCapabilityDetector.DetectionFailure.schemaDecodeFailed(role)
        }
    }
}
