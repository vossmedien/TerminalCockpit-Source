import CodexRuntime
import Foundation

struct BenchmarkEnvironmentCollection: Sendable {
    let evidence: EnvironmentEvidence
    let benchmarkArtifact: BenchmarkArtifactIdentity
}

enum EnvironmentCollector {
    static func collect(
        options: BenchmarkOptions,
        runtime: CodexRuntimeMetadata,
        executor: any CodexProcessExecuting,
    ) async throws -> BenchmarkEnvironmentCollection {
        async let product = text(
            executor: executor,
            executable: "/usr/bin/sw_vers",
            arguments: ["-productVersion"],
        )
        async let hardware = text(
            executor: executor,
            executable: "/usr/sbin/sysctl",
            arguments: ["-n", "machdep.cpu.brand_string"],
        )
        async let memory = text(
            executor: executor,
            executable: "/usr/sbin/sysctl",
            arguments: ["-n", "hw.memsize"],
        )
        async let source = sourceEvidence(options: options, executor: executor)
        let benchmarkArtifact = try BenchmarkArtifactIdentity.captureCurrent()
        guard let codexIdentity = runtime.executableIdentity else {
            throw BenchmarkPreflightError.untrustedExecutable
        }
        let values = try await (product, hardware, memory, source)
        guard let memoryBytes = UInt64(values.2) else { throw BenchmarkEnvironmentError.invalidOutput }
        let evidence = EnvironmentEvidence(
            macOSVersion: values.0,
            hardware: values.1,
            memoryBytes: memoryBytes,
            codexVersion: runtime.version,
            buildConfiguration: buildConfiguration,
            codexTrust: "official_openai_apple_silicon",
            codexExecutableIdentity: .init(identity: codexIdentity),
            benchmarkArtifact: benchmarkArtifact.evidence,
            source: values.3,
        )
        return BenchmarkEnvironmentCollection(
            evidence: evidence,
            benchmarkArtifact: benchmarkArtifact,
        )
    }
}

extension EnvironmentCollector {
    static func text(
        executor: any CodexProcessExecuting,
        executable: String,
        arguments: [String],
    ) async throws -> String {
        let result = try await executor.run(
            executable: URL(filePath: executable),
            arguments: arguments,
            environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"],
            timeout: .seconds(10),
        )
        guard result.status == 0,
              result.stderr.isEmpty,
              let output = String(data: result.stdout, encoding: .utf8)
        else {
            throw BenchmarkEnvironmentError.commandFailed
        }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BenchmarkEnvironmentError.invalidOutput }
        return trimmed
    }

    static func sourceEvidence(
        options: BenchmarkOptions,
        executor: any CodexProcessExecuting,
    ) async throws -> SourceEvidence {
        guard CodexRuntimePaths.canonicalExistingURL(options.sourceRoot)?.path == options.sourceRoot.path else {
            throw BenchmarkPreflightError.sourceBindingFailed
        }
        async let revision = text(
            executor: executor,
            executable: "/usr/bin/git",
            arguments: ["-C", options.sourceRoot.path, "rev-parse", "HEAD"],
        )
        async let status = gitStatus(options: options, executor: executor)
        async let indexFlags = gitIndexFlagsAreClean(options: options, executor: executor)
        let (actual, clean, flagsClean) = try await (revision.lowercased(), status, indexFlags)
        return SourceEvidence(
            expectedRevision: options.expectedSourceRevision,
            actualRevision: actual,
            revisionMatched: actual == options.expectedSourceRevision,
            trackedTreeClean: clean,
            indexFlagsClean: flagsClean,
        )
    }
}

private extension EnvironmentCollector {
    static var buildConfiguration: String {
        #if DEBUG
            "debug"
        #else
            "release"
        #endif
    }

    static func gitStatus(
        options: BenchmarkOptions,
        executor: any CodexProcessExecuting,
    ) async throws -> Bool {
        let result = try await executor.run(
            executable: URL(filePath: "/usr/bin/git"),
            arguments: ["-C", options.sourceRoot.path, "status", "--porcelain=v1", "--untracked-files=all"],
            environment: ["PATH": "/usr/bin:/bin"],
            timeout: .seconds(10),
        )
        guard result.status == 0, result.stderr.isEmpty else { throw BenchmarkEnvironmentError.commandFailed }
        return result.stdout.isEmpty
    }

    static func gitIndexFlagsAreClean(
        options: BenchmarkOptions,
        executor: any CodexProcessExecuting,
    ) async throws -> Bool {
        let result = try await executor.run(
            executable: URL(filePath: "/usr/bin/git"),
            arguments: ["-C", options.sourceRoot.path, "ls-files", "-v"],
            environment: ["PATH": "/usr/bin:/bin"],
            timeout: .seconds(10),
        )
        guard result.status == 0, result.stderr.isEmpty,
              let output = String(data: result.stdout, encoding: .utf8)
        else {
            throw BenchmarkEnvironmentError.commandFailed
        }
        return output.split(separator: "\n").allSatisfy { $0.first == "H" }
    }
}

enum BenchmarkEnvironmentError: Error, Equatable {
    case commandFailed
    case invalidArtifact
    case invalidOutput
}
