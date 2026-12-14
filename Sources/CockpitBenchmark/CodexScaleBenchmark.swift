import Foundation
import PerformanceSupport
import TerminalAPI
import TerminalSwiftTermAdapter

struct BenchmarkReadyResult: Sendable {
    var latencies: [Double] = []
    var readyIndices: Set<Int> = []
    var issues: [BenchmarkIssue] = []
    var unclassifiedTUISignals: [Int: BenchmarkTUISignalEvidence] = [:]
    var observations: [Int: BenchmarkReadinessObservation] = [:]
}

@MainActor
struct CodexScaleBenchmark {
    let runtime: BenchmarkRuntimeContext
    let lifecycleReaper: BenchmarkLifecycleReaper

    init(
        runtime: BenchmarkRuntimeContext,
        lifecycleReaper: BenchmarkLifecycleReaper = .init(),
    ) {
        self.runtime = runtime
        self.lifecycleReaper = lifecycleReaper
    }

    func run(sessionCount: Int) async -> ScaleEvidence {
        let monitor = MainThreadHangMonitor()
        defer { monitor.stop() }
        let sessions = (0 ..< sessionCount).map { _ in SwiftTermSession() }
        let clock = ContinuousClock()
        var state = BenchmarkScaleRunState()
        monitor.start()

        await launch(sessions: sessions, clock: clock, state: &state)
        await refreshProcessTree(state: &state)
        let ready = await collectReady(sessions: sessions, state: &state, clock: clock)
        try? await Task.sleep(for: .seconds(1))
        return await completeMeasurement(
            sessionCount: sessionCount,
            sessions: sessions,
            state: &state,
            ready: ready,
            clock: clock,
            monitor: monitor,
        )
    }
}

private extension CodexScaleBenchmark {
    func completeMeasurement(
        sessionCount: Int,
        sessions: [SwiftTermSession],
        state: inout BenchmarkScaleRunState,
        ready: BenchmarkReadyResult,
        clock: ContinuousClock,
        monitor: MainThreadHangMonitor,
    ) async -> ScaleEvidence {
        let inputLatencies = await measureInput(
            sessions: sessions,
            readyIndices: ready.readyIndices,
            clock: clock,
            issues: &state.issues,
        )
        let samples: [BenchmarkIdleProcessSample]
        if let processTree = state.processTree {
            samples = await sampleProcessTree(processTree: processTree, issues: &state.issues)
        } else {
            state.issues.append(BenchmarkIssue(.processSampleFailed))
            samples = []
        }
        let lifecycle = await lifecycleReaper.reap(
            sessions,
            processTree: state.processTree,
            captureFailure: state.processTreeFailure,
        )
        if !lifecycle.passed {
            state.issues.append(BenchmarkIssue(.lifecycleCleanupFailed))
        }
        return makeEvidence(
            sessionCount: sessionCount,
            state: state,
            ready: ready,
            inputLatencies: inputLatencies,
            samples: samples,
            monitor: monitor,
            lifecycle: lifecycle,
        )
    }
}

extension CodexScaleBenchmark {
    func runReadinessProbe() async -> ReadinessProbeEvidence {
        let monitor = MainThreadHangMonitor()
        defer { monitor.stop() }
        let sessions = [SwiftTermSession()]
        let clock = ContinuousClock()
        var state = BenchmarkScaleRunState()
        monitor.start()

        await launch(sessions: sessions, clock: clock, state: &state)
        await refreshProcessTree(state: &state)
        let ready = await collectReady(sessions: sessions, state: &state, clock: clock)
        let lifecycle = await lifecycleReaper.reap(
            sessions,
            processTree: state.processTree,
            captureFailure: state.processTreeFailure,
        )
        if !lifecycle.passed {
            state.issues.append(BenchmarkIssue(.lifecycleCleanupFailed))
        }
        return ReadinessProbeEvidence(
            sessionCount: 1,
            startedSessionCount: state.rootIdentifiers.count,
            authenticatedReadySessionCount: ready.readyIndices.count,
            observations: ready.orderedObservations,
            mainThreadDelayMillisecondsMax: monitor.maximumDelayMilliseconds,
            mainThreadDelaysOver100Milliseconds: monitor.delaysOver100Milliseconds,
            lifecycle: lifecycle,
            errors: state.issues,
        )
    }
}

private extension CodexScaleBenchmark {
    func refreshProcessTree(state: inout BenchmarkScaleRunState) async {
        guard let currentTree = state.processTree,
              let refreshedTree = try? await lifecycleReaper.capture(rootIdentifiers: state.rootIdentifiers),
              let combinedTree = try? currentTree.combining(refreshedTree)
        else {
            return
        }
        state.processTree = combinedTree
    }

    func collectReady(
        sessions: [SwiftTermSession],
        state: inout BenchmarkScaleRunState,
        clock: ContinuousClock,
    ) async -> BenchmarkReadyResult {
        let ready = await waitForReady(sessions: sessions, started: state.started, clock: clock)
        state.issues += ready.issues
        return ready
    }

    func launch(
        sessions: [SwiftTermSession],
        clock: ContinuousClock,
        state: inout BenchmarkScaleRunState,
    ) async {
        for (index, session) in sessions.enumerated() {
            session.resizeSurface(to: CGSize(width: 900, height: 600))
            let prepared: PreparedTerminalLaunchConfiguration
            let launchConfiguration = configuration()
            do {
                prepared = try await runtime.prepareLaunch(launchConfiguration)
                state.launchIdentityValidationCount += 1
            } catch {
                state.issues.append(BenchmarkIssue(.launchValidationFailed, sessionIndex: index))
                return
            }
            var cleanupTree: BenchmarkProcessTree?
            do {
                let started = clock.now
                try session.start(preparedConfiguration: prepared)
                guard let processIdentifier = session.processIdentifier else {
                    throw BenchmarkLaunchError.missingProcess
                }
                state.started[index] = started
                state.rootIdentifiers.append(processIdentifier)
                do {
                    cleanupTree = try await captureCleanupTree(processIdentifier)
                } catch {
                    state.processTreeFailure = BenchmarkLifecycleFailureCode(error)
                    state.issues.append(BenchmarkIssue(.processBindingFailed, sessionIndex: index))
                    throw error
                }
                let discoveredTree = try await lifecycleReaper.capture(rootIdentifiers: [processIdentifier])
                let tree = try cleanupTree?.combining(discoveredTree) ?? discoveredTree
                state.processTree = try state.processTree?.combining(tree) ?? tree
                try await stagger(after: index, sessionCount: sessions.count)
            } catch {
                let lifecycle = await lifecycleReaper.reap([session], processTree: cleanupTree)
                if !lifecycle.passed {
                    state.issues.append(BenchmarkIssue(.lifecycleCleanupFailed, sessionIndex: index))
                }
                state.issues.append(BenchmarkIssue(.launchFailed, sessionIndex: index))
                return
            }
        }
    }

    func stagger(after index: Int, sessionCount: Int) async throws {
        let milliseconds = runtime.options.launchStaggerMilliseconds
        guard index < sessionCount - 1, milliseconds > 0 else { return }
        try await Task.sleep(for: .milliseconds(milliseconds))
    }

    func captureCleanupTree(_ processIdentifier: Int32) async throws -> BenchmarkProcessTree {
        try await BenchmarkProcessTree.captureKernelBoundRootsEventually(
            [processIdentifier],
            expectedExecutablePath: runtime.options.codexURL.path,
        )
    }

    func configuration() -> TerminalLaunchConfiguration {
        BenchmarkProcessGroupLauncher.wrap(TerminalLaunchConfiguration(
            executable: runtime.options.codexURL,
            arguments: runtime.profile.arguments,
            workingDirectory: runtime.options.workingDirectory,
            environment: runtime.launchEnvironment,
            inheritsEnvironment: false,
            scrollbackLines: 2000,
        ))
    }

    func makeEvidence(
        sessionCount: Int,
        state: BenchmarkScaleRunState,
        ready: BenchmarkReadyResult,
        inputLatencies: [Double],
        samples: [BenchmarkIdleProcessSample],
        monitor: MainThreadHangMonitor,
        lifecycle: LifecycleEvidence,
    ) -> ScaleEvidence {
        let totals = scaleTotals(samples: samples, sessionCount: sessionCount)
        return ScaleEvidence(
            sessionCount: sessionCount,
            startedSessionCount: state.rootIdentifiers.count,
            authenticatedReadySessionCount: ready.readyIndices.count,
            launchIdentityValidationCount: state.launchIdentityValidationCount,
            readyMillisecondsP95: percentile(ready.latencies, fraction: 0.95),
            inputMillisecondsP50: percentile(inputLatencies, fraction: 0.50),
            inputMillisecondsP95: percentile(inputLatencies, fraction: 0.95),
            inputMillisecondsMax: inputLatencies.max() ?? 0,
            expectedInputSampleCount: runtime.options.inputIterations * sessionCount,
            actualInputSampleCount: inputLatencies.count,
            appRSSKilobytesMax: samples.map(\.appRSSKilobytes).max() ?? 0,
            childRSSKilobytesMax: samples.map(\.childRSSKilobytes).max() ?? 0,
            totalRSSKilobytesMax: totals.rss,
            appCPUPercentAverage: average(samples.map(\.appCPUPercent)),
            childCPUPercentAverage: average(samples.map(\.childCPUPercent)),
            totalCPUPercentAverage: totals.cpuAverage,
            totalCPUPercentMax: totals.cpuMaximum,
            processCountMinimum: samples.map(\.processCount).min() ?? 0,
            processCountMaximum: samples.map(\.processCount).max() ?? 0,
            boundSessionRootCountMinimum: samples.map(\.boundSessionRootCount).min() ?? 0,
            boundSessionGroupCountMinimum: samples.map(\.boundSessionGroupCount).min() ?? 0,
            idleCPUTimeWindowMillisecondsMinimum: samples.map(\.cpuTimeWindowMilliseconds).min() ?? 0,
            idleCPUTimeWindowMillisecondsMaximum: samples.map(\.cpuTimeWindowMilliseconds).max() ?? 0,
            normalizedTotalRSSKilobytesPerSessionMax: totals.normalizedRSS,
            normalizedTotalCPUPercentPerSessionAverage: totals.normalizedCPU,
            idleSettleSeconds: runtime.options.idleSettleSeconds,
            idleCPUTimeWindowMilliseconds: runtime.options.idleCPUTimeWindowMilliseconds,
            expectedIdleSampleCount: runtime.options.sampleCount,
            actualIdleSampleCount: samples.count,
            launchStaggerMilliseconds: runtime.options.launchStaggerMilliseconds,
            readyTimeoutSeconds: runtime.options.readyTimeoutSeconds,
            mainThreadDelayMillisecondsMax: monitor.maximumDelayMilliseconds,
            mainThreadDelaysOver100Milliseconds: monitor.delaysOver100Milliseconds,
            unclassifiedTUISignals: ready.orderedUnclassifiedTUISignals,
            lifecycle: lifecycle,
            errors: state.issues,
        )
    }

    func scaleTotals(
        samples: [BenchmarkIdleProcessSample],
        sessionCount: Int,
    ) -> BenchmarkScaleTotals {
        let rss = samples.map(\.totalRSSKilobytes).max() ?? 0
        let cpuValues = samples.map(\.totalCPUPercent)
        let cpuAverage = average(cpuValues)
        guard sessionCount > 0 else {
            return BenchmarkScaleTotals(
                rss: rss,
                cpuAverage: cpuAverage,
                cpuMaximum: cpuValues.max() ?? 0,
                normalizedRSS: .nan,
                normalizedCPU: .nan,
            )
        }
        return BenchmarkScaleTotals(
            rss: rss,
            cpuAverage: cpuAverage,
            cpuMaximum: cpuValues.max() ?? 0,
            normalizedRSS: Double(rss) / Double(sessionCount),
            normalizedCPU: cpuAverage / Double(sessionCount),
        )
    }

    func average(_ values: [Double]) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }
}

private enum BenchmarkLaunchError: Error {
    case missingProcess
}
