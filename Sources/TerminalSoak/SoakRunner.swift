import Foundation
import PerformanceSupport
import TerminalAPI
import TerminalSwiftTermAdapter

@MainActor
struct SoakRunner {
    let options: SoakOptions

    func run() async -> SoakReport {
        let clock = ContinuousClock()
        let startInstant = clock.now
        let startedAt = Date()
        let monitor = MainThreadHangMonitor()
        let harness = SoakHarness(options: options)
        let (sessions, recorders, launchErrors) = harness.startSessions()
        var measurements = SoakMeasurements(errors: launchErrors)
        monitor.start()

        if measurements.errors.isEmpty {
            measurements = await runWorkload(
                sessions: sessions,
                harness: harness,
                clock: clock,
                measurements: measurements,
            )
        }
        measurements.errors += await harness.stopSessions(sessions, recorders: recorders, clock: clock)
        monitor.stop()

        return report(
            measurements: measurements,
            startedAt: startedAt,
            duration: clock.now - startInstant,
            monitor: monitor,
        )
    }

    private func runWorkload(
        sessions: [SwiftTermSession],
        harness: SoakHarness,
        clock: ContinuousClock,
        measurements initialMeasurements: SoakMeasurements,
    ) async -> SoakMeasurements {
        var measurements = initialMeasurements
        measurements.errors += await harness.prepareShells(sessions)
        let switches = harness.switchRenderers(sessions)
        measurements.rendererSwitches = switches.count
        measurements.maximumActiveRenderers = switches.maximumActive
        measurements.errors += switches.errors

        let burst = await harness.runBurst(session: sessions.first, clock: clock)
        measurements.burstMilliseconds = burst.burstMilliseconds
        measurements.replayStressMilliseconds = burst.replayMilliseconds
        measurements.replayBytesRetained = burst.retainedBytes
        measurements.replayByteCapacity = burst.capacityBytes
        measurements.errors += burst.errors
        measurements.errors += await harness.warmScrollbacks(sessions, clock: clock)
        try? await Task.sleep(for: .seconds(10))
        _ = try? await ProcessSampler.sample(rootPID: ProcessInfo.processInfo.processIdentifier)
        try? await Task.sleep(for: .seconds(1))

        await appendResourceSample(to: &measurements)
        measurements = await exercise(
            sessions: sessions,
            harness: harness,
            clock: clock,
            startInstant: clock.now,
            measurements: measurements,
        )
        await appendResourceSample(to: &measurements)
        return measurements
    }

    private func exercise(
        sessions: [SwiftTermSession],
        harness: SoakHarness,
        clock: ContinuousClock,
        startInstant: ContinuousClock.Instant,
        measurements initialMeasurements: SoakMeasurements,
    ) async -> SoakMeasurements {
        var measurements = initialMeasurements
        var nextSample = clock.now.advanced(by: .seconds(5))
        while clock.now - startInstant < options.duration, measurements.errors.isEmpty {
            let iteration = await exerciseIteration(
                sessions: sessions,
                harness: harness,
                number: measurements.iterations,
                clock: clock,
            )
            measurements.latencies += iteration.latencies
            measurements.errors += iteration.errors
            measurements.iterations += 1
            if clock.now >= nextSample {
                await appendResourceSample(to: &measurements)
                nextSample = clock.now.advanced(by: .seconds(5))
            }
            try? await Task.sleep(for: .seconds(1))
        }
        return measurements
    }

    private func exerciseIteration(
        sessions: [SwiftTermSession],
        harness: SoakHarness,
        number: Int,
        clock: ContinuousClock,
    ) async -> SoakIterationResult {
        var result = SoakIterationResult()
        for (index, session) in sessions.enumerated() {
            harness.resize(session, index: number + index)
            let marker = "SOAK-\(number)-\(index)"
            let sentAt = clock.now
            do {
                session.setDiagnosticOutputMarker(marker)
                try session.send(Data("printf 'SOAK-%s-%s\\n' '\(number)' '\(index)'\n".utf8))
                try await harness.waitFor(marker: marker, in: session, clock: clock)
                result.latencies.append(SoakMath.milliseconds(clock.now - sentAt))
            } catch {
                result.errors.append("iteration[\(number)] session[\(index)]: \(error)")
            }
        }
        return result
    }

    private func appendResourceSample(to measurements: inout SoakMeasurements) async {
        do {
            let sample = try await ProcessSampler.sample(rootPID: ProcessInfo.processInfo.processIdentifier)
            measurements.resourceSamples.append(sample)
        } catch {
            measurements.errors.append("process sample: \(error.localizedDescription)")
        }
    }

    private func report(
        measurements: SoakMeasurements,
        startedAt: Date,
        duration: Duration,
        monitor: MainThreadHangMonitor,
    ) -> SoakReport {
        let appRSSGrowth = SoakMath.resourceGrowth(measurements.resourceSamples.map(\.appRSSKilobytes))
        let provisional = SoakReport(
            startedAt: startedAt,
            finishedAt: Date(),
            requestedSeconds: SoakMath.seconds(options.duration),
            actualSeconds: SoakMath.seconds(duration),
            sessionCount: options.sessionCount,
            iterations: measurements.iterations,
            inputOperations: measurements.iterations * options.sessionCount,
            resizeOperations: measurements.iterations * options.sessionCount,
            rendererSwitchOperations: measurements.rendererSwitches,
            maximumActiveRenderers: measurements.maximumActiveRenderers,
            burstLineCount: options.burstLineCount,
            burstMilliseconds: measurements.burstMilliseconds,
            scrollbackWarmupLineCount: options.scrollbackWarmupLineCount,
            replayStressBytesWritten: options.replayStressBytes,
            replayStressMilliseconds: measurements.replayStressMilliseconds,
            replayBytesRetained: measurements.replayBytesRetained,
            replayByteCapacity: measurements.replayByteCapacity,
            latencyMillisecondsP50: SoakMath.percentile(measurements.latencies, fraction: 0.50),
            latencyMillisecondsP95: SoakMath.percentile(measurements.latencies, fraction: 0.95),
            latencyMillisecondsMax: measurements.latencies.max() ?? 0,
            latencyOverTwoSecondsCount: measurements.latencies.count { $0 > 2000 },
            processSamples: measurements.resourceSamples,
            appRSSKilobytesMax: measurements.resourceSamples.map(\.appRSSKilobytes).max() ?? 0,
            appRSSKilobytesGrowth: appRSSGrowth,
            appCPUPercentAverage: SoakMath.average(measurements.resourceSamples.map(\.appCPUPercent)),
            childRSSKilobytesMax: measurements.resourceSamples.map(\.childRSSKilobytes).max() ?? 0,
            childCPUPercentAverage: SoakMath.average(measurements.resourceSamples.map(\.childCPUPercent)),
            mainThreadDelayMillisecondsMax: monitor.maximumDelayMilliseconds,
            mainThreadDelaysOver100Milliseconds: monitor.delaysOver100Milliseconds,
            budgetViolations: [],
            errors: measurements.errors,
        )
        return replacingBudgetViolations(in: provisional)
    }

    private func replacingBudgetViolations(in report: SoakReport) -> SoakReport {
        let growthLimit = max(8 * 1024, (report.processSamples.first?.appRSSKilobytes ?? 0) / 10)
        var violations: [String] = []
        if report.rendererSwitchOperations != options.rendererSwitchCount {
            violations.append("Renderer switch count did not reach \(options.rendererSwitchCount).")
        }
        if report.maximumActiveRenderers > 1 {
            violations.append("More than one renderer was active.")
        }
        if report.latencyMillisecondsP95 > 32 {
            violations.append("Input P95 exceeded 32 ms.")
        }
        if report.appRSSKilobytesMax > 250 * 1024 {
            violations.append("App RSS exceeded 250 MB.")
        }
        if report.processSamples.count >= 12, report.appRSSKilobytesGrowth > growthLimit {
            violations.append("App RSS growth exceeded \(growthLimit) KB.")
        }
        if report.replayByteCapacity == 0 || report.replayBytesRetained > report.replayByteCapacity {
            violations.append("Renderer replay trace was not bounded.")
        }
        if report.mainThreadDelaysOver100Milliseconds > 0 {
            violations.append("Main-thread delay exceeded 100 ms.")
        }
        return report.withBudgetViolations(violations)
    }
}

enum SoakTimeoutError: Error {
    case marker(String)
}
