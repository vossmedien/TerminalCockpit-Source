import AppKit
import Foundation

@main
enum CockpitBenchmarkMain {
    @MainActor
    static func main() async {
        if BenchmarkProcessGroupLauncher.runIfRequested() {
            return
        }
        // The benchmark drives a native SwiftTerm view, as the regular product does.
        _ = NSApplication.shared
        if CommandLine.arguments.dropFirst() == ["--burst-only"] {
            await runIsolatedBurst()
            return
        }
        do {
            let options = try BenchmarkOptions.parse()
            let runtime = try await BenchmarkPreflight.run(options: options)
            if options.readinessProbe {
                try await writeReadinessProbe(runtime: runtime)
                return
            }
            let scales = await measureScales(runtime: runtime)
            FileHandle.standardError.write(Data("[M0.4] measuring 10,000-line burst\n".utf8))
            let burst = await TerminalBurstBenchmark().run()
            let validation = await runtime.validateAfterRun()
            let report = BenchmarkReport(
                generatedAt: Date(),
                options: BenchmarkOptionsEvidence(options: options),
                environment: runtime.environment,
                runtime: runtimeEvidence(validation: validation),
                scales: scales,
                burst: burst,
            )
            try await runtime.write(report)
            print("M0.4 benchmark report written securely.")
            guard report.passed else { Foundation.exit(EXIT_FAILURE) }
        } catch {
            FileHandle.standardError.write(Data("M0.4 benchmark failed closed.\n".utf8))
            Foundation.exit(EXIT_FAILURE)
        }
    }
}

private struct ReadinessProbeReport: Encodable, Sendable {
    let schemaVersion = 1
    let kind = "readiness_probe_only"
    let generatedAt: Date
    let options: BenchmarkOptionsEvidence
    let environment: EnvironmentEvidence
    let runtime: RuntimeEvidence
    let evidence: ReadinessProbeEvidence
    /// A one-session readiness diagnosis never establishes M0.4 performance evidence.
    let m04PerformanceGatePassed = false

    /// The probe itself still fails closed on launch/readiness, cleanup, or provenance failures.
    var passed: Bool {
        evidence.sessionCount == 1
            && evidence.startedSessionCount == evidence.sessionCount
            && evidence.authenticatedReadySessionCount == evidence.sessionCount
            && evidence.lifecycle.passed
            && evidence.errors.isEmpty
            && runtime.officialExecutableValidated
            && runtime.codexVersionMatched
            && runtime.privateProfileValidated
            && runtime.profileIdentityStableAfterRun
            && runtime.executableIdentityStableAfterRun
            && runtime.benchmarkArtifactStableAfterRun
            && runtime.sourceBindingStableAfterRun
            && runtime.workingDirectoryStableAfterRun
            && runtime.secureExclusiveReportDestination
    }
}

private extension CockpitBenchmarkMain {
    @MainActor
    static func writeReadinessProbe(runtime: BenchmarkRuntimeContext) async throws {
        let evidence = await CodexScaleBenchmark(runtime: runtime).runReadinessProbe()
        let validation = await runtime.validateAfterRun()
        let report = ReadinessProbeReport(
            generatedAt: Date(),
            options: BenchmarkOptionsEvidence(options: runtime.options),
            environment: runtime.environment,
            runtime: runtimeEvidence(validation: validation),
            evidence: evidence,
        )
        try await runtime.write(report)
        print("Readiness-Probe-Bericht sicher geschrieben.")
        guard report.passed else { Foundation.exit(EXIT_FAILURE) }
    }

    @MainActor
    static func runIsolatedBurst() async {
        // This diagnostic starts one local zsh PTY only; it never starts Codex or a scale matrix.
        let burst = await TerminalBurstBenchmark().run()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(burst) else {
            Foundation.exit(EXIT_FAILURE)
        }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
        guard burst.evidenceComplete else { Foundation.exit(EXIT_FAILURE) }
    }

    @MainActor
    static func measureScales(runtime: BenchmarkRuntimeContext) async -> [ScaleEvidence] {
        var scales: [ScaleEvidence] = []
        for count in runtime.options.sessionCounts {
            FileHandle.standardError.write(Data("[M0.4] measuring \(count) Codex sessions\n".utf8))
            let evidence = await CodexScaleBenchmark(runtime: runtime).run(sessionCount: count)
            scales.append(evidence)
        }
        return scales
    }

    static func runtimeEvidence(validation: BenchmarkPostRunValidation) -> RuntimeEvidence {
        RuntimeEvidence(
            officialExecutableValidated: true,
            codexVersionMatched: true,
            privateProfileValidated: true,
            profileIdentityStableAfterRun: validation.profileIdentityStable,
            executableIdentityStableAfterRun: validation.executableIdentityStable,
            benchmarkArtifactStableAfterRun: validation.benchmarkArtifactStable,
            sourceBindingStableAfterRun: validation.sourceBindingStable,
            workingDirectoryStableAfterRun: validation.workingDirectoryStable,
            secureExclusiveReportDestination: true,
        )
    }
}
