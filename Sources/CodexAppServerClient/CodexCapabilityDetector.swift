import CodexAppServerProtocol
import CodexRuntime
import Foundation

public enum CodexCapabilityDetector {
    public static func detect(
        executableURL: URL,
        expectedExecutableIdentity: CodexExecutableIdentity? = nil,
    ) async throws -> CodexCapabilityReport {
        try await detect(
            executableURL: executableURL,
            expectedExecutableIdentity: expectedExecutableIdentity,
            processExecutor: CodexProcessExecutor(),
            maximumSchemaBytes: CodexCapabilityCommandRunner.defaultMaximumSchemaBytes,
        )
    }

    static func detect(
        executableURL: URL,
        expectedExecutableIdentity: CodexExecutableIdentity? = nil,
        processExecutor: any CodexProcessExecuting,
        maximumSchemaBytes: Int = CodexCapabilityCommandRunner.defaultMaximumSchemaBytes,
    ) async throws -> CodexCapabilityReport {
        let commandRunner = CodexCapabilityCommandRunner(
            executableURL: executableURL,
            expectedExecutableIdentity: expectedExecutableIdentity,
            processExecutor: processExecutor,
            maximumSchemaBytes: maximumSchemaBytes,
        )
        let version: String
        do {
            version = try await commandRunner.detectVersion()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return conservativeReport(cliVersion: "unknown", diagnostic: sanitizedDiagnostic(for: error))
        }
        let root = FileManager.default.temporaryDirectory
            .appending(path: "terminal-cockpit-capabilities-\(UUID().uuidString)", directoryHint: .isDirectory)

        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let stableSchema = try await commandRunner.generateSchema(root: root, role: .stable)
            let experimentalSchema = try await commandRunner.generateSchema(root: root, role: .experimental)
            return makeReport(
                cliVersion: version,
                stableSchema: stableSchema,
                experimentalSchema: experimentalSchema,
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return conservativeReport(cliVersion: version, diagnostic: sanitizedDiagnostic(for: error))
        }
    }
}

extension CodexCapabilityDetector {
    enum SchemaRole: String, Sendable {
        case stable
        case experimental
    }

    enum SchemaParseError: Error, Equatable, Sendable {
        case missingClientRequest
        case emptyClientRequest
        case malformedClientRequest

        var diagnosticFragment: String {
            switch self {
            case .missingClientRequest: "missing_client_request"
            case .emptyClientRequest: "empty_client_request"
            case .malformedClientRequest: "malformed_client_request"
            }
        }
    }

    enum DetectionFailure: Error, Sendable {
        case versionCommandFailed
        case schemaGenerationFailed(SchemaRole)
        case schemaReadFailed(SchemaRole)
        case schemaTooLarge(SchemaRole)
        case schemaDecodeFailed(SchemaRole)

        var diagnostic: String {
            switch self {
            case .versionCommandFailed:
                "capability_version_command_failed"
            case let .schemaGenerationFailed(role):
                "capability_schema_\(role.rawValue)_generation_failed"
            case let .schemaReadFailed(role):
                "capability_schema_\(role.rawValue)_read_failed"
            case let .schemaTooLarge(role):
                "capability_schema_\(role.rawValue)_too_large"
            case let .schemaDecodeFailed(role):
                "capability_schema_\(role.rawValue)_decode_failed"
            }
        }
    }

    static func makeReport(
        cliVersion: String,
        stableSchema: JSONValue,
        experimentalSchema: JSONValue,
    ) -> CodexCapabilityReport {
        let stable: Set<String>
        do {
            stable = try requestMethods(in: stableSchema)
        } catch let error as SchemaParseError {
            return conservativeReport(cliVersion: cliVersion, diagnostic: schemaDiagnostic(.stable, error))
        } catch {
            return conservativeReport(cliVersion: cliVersion, diagnostic: "capability_schema_stable_invalid")
        }

        let experimentalBundle: Set<String>
        do {
            experimentalBundle = try requestMethods(in: experimentalSchema)
        } catch let error as SchemaParseError {
            return conservativeReport(cliVersion: cliVersion, diagnostic: schemaDiagnostic(.experimental, error))
        } catch {
            return conservativeReport(cliVersion: cliVersion, diagnostic: "capability_schema_experimental_invalid")
        }

        guard stable.contains(AppServerRequestMethod.initialize.rawValue) else {
            return conservativeReport(
                cliVersion: cliVersion,
                diagnostic: "capability_schema_stable_missing_initialize",
            )
        }
        guard stable.isSubset(of: experimentalBundle) else {
            return conservativeReport(
                cliVersion: cliVersion,
                diagnostic: "capability_schema_experimental_missing_stable_methods",
            )
        }

        return CodexCapabilityReport(
            cliVersion: cliVersion,
            source: .generatedSchema,
            stableMethods: stable,
            experimentalMethods: experimentalBundle.subtracting(stable),
            diagnostic: nil,
            serverRequests: serverRequestReport(stableSchema: stableSchema, experimentalSchema: experimentalSchema),
        )
    }

    static func requestMethods(
        in root: JSONValue, definition: String = "ClientRequest", allowEmpty: Bool = false,
    ) throws -> Set<String> {
        guard let rootObject = root.objectValue,
              let definitionsValue = rootObject["definitions"]
        else { throw SchemaParseError.missingClientRequest }
        guard let definitions = definitionsValue.objectValue else {
            throw SchemaParseError.malformedClientRequest
        }
        guard let clientRequestValue = definitions[definition] else {
            throw SchemaParseError.missingClientRequest
        }
        guard let clientRequest = clientRequestValue.objectValue else {
            throw SchemaParseError.malformedClientRequest
        }
        guard let oneOfValue = clientRequest["oneOf"] else {
            throw SchemaParseError.missingClientRequest
        }
        guard let requests = oneOfValue.arrayValue else {
            throw SchemaParseError.malformedClientRequest
        }
        guard allowEmpty || !requests.isEmpty else {
            throw SchemaParseError.emptyClientRequest
        }

        var methods = Set<String>()
        for request in requests {
            guard let methodValues = request.objectValue?["properties"]?.objectValue?["method"]?
                .objectValue?["enum"]?.arrayValue,
                methodValues.count == 1,
                let method = methodValues[0].stringValue,
                !method.isEmpty,
                method.trimmingCharacters(in: .whitespacesAndNewlines) == method,
                methods.insert(method).inserted
            else {
                throw SchemaParseError.malformedClientRequest
            }
        }
        return methods
    }

    static func conservativeReport(cliVersion: String, diagnostic: String) -> CodexCapabilityReport {
        CodexCapabilityReport(
            cliVersion: cliVersion,
            source: .conservativeFallback,
            stableMethods: [AppServerRequestMethod.initialize.rawValue],
            experimentalMethods: [],
            diagnostic: diagnostic,
        )
    }

    static func sanitizedDiagnostic(for error: Error) -> String {
        if let identityError = error as? CodexExecutableIdentityError {
            return switch identityError {
            case .changed: "capability_executable_identity_changed"
            case .unavailable: "capability_executable_identity_unavailable"
            }
        }
        return (error as? DetectionFailure)?.diagnostic ?? "capability_detection_failed"
    }

    private static func schemaDiagnostic(_ role: SchemaRole, _ error: SchemaParseError) -> String {
        "capability_schema_\(role.rawValue)_\(error.diagnosticFragment)"
    }
}
