import CodexLaunchAdapter
import CodexRuntime
import Foundation
import SessionFeature

@main
struct CodexRuntimeProbeMain {
    static func main() async {
        do {
            let options = try RuntimeProbeOptions.parse(CommandLine.arguments)
            let report = try await run(options: options)
            try report.write(to: options.outputURL)
            print("Codex runtime probe: \(report.version), cache \(report.cachedEnvironmentMilliseconds) ms")
        } catch {
            print(error.localizedDescription)
            Foundation.exit(EXIT_FAILURE)
        }
    }

    private static func run(options: RuntimeProbeOptions) async throws -> RuntimeProbeReport {
        let clock = ContinuousClock()
        let cache = LoginShellEnvironmentCache()
        let firstStarted = clock.now
        let first = try await cache.snapshot()
        let firstDuration = milliseconds(clock.now - firstStarted)
        let cachedStarted = clock.now
        let cached = try await cache.snapshot()
        let cachedDuration = milliseconds(clock.now - cachedStarted)
        let resolution = try CodexExecutableLocator().locate(environment: first.values)
        let metadata = try await CodexRuntimeInspector().inspect(
            executableURL: resolution.url,
            environment: first.values,
        )
        let planner = CodexLaunchPlanner(
            environmentCache: cache,
            inspector: CodexRuntimeInspector(),
        )
        let plan = try await planner.makePlan(
            for: CodexLaunchRequest(
                workingDirectory: options.workingDirectory,
                arguments: ["--version"],
            ),
        )
        return RuntimeProbeReport(
            capturedAt: Date(),
            executablePath: resolution.url.path,
            executableSource: resolution.source.rawValue,
            version: metadata.version,
            supportsAppServer: metadata.supportsAppServer,
            supportsModelSelection: metadata.supportsModelSelection,
            supportsResume: metadata.supportsResume,
            supportsWorkingDirectory: metadata.supportsWorkingDirectory,
            shellPath: first.shellURL.path,
            environmentEntryCount: first.values.count,
            initialEnvironmentMilliseconds: firstDuration,
            cachedEnvironmentMilliseconds: cachedDuration,
            cacheReused: first.capturedAt == cached.capturedAt,
            launchPlanValidated: plan.configuration.executable == resolution.url,
        )
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}
