import Foundation
import PerformanceSupport
import TerminalSwiftTermAdapter

extension CodexScaleBenchmark {
    func measureInput(
        sessions: [SwiftTermSession],
        readyIndices: Set<Int>,
        clock: ContinuousClock,
        issues: inout [BenchmarkIssue],
    ) async -> [Double] {
        var latencies: [Double] = []
        for iteration in 0 ..< runtime.options.inputIterations {
            for index in sessions.indices {
                guard readyIndices.contains(index), sessions[index].isRunning else {
                    issues.append(BenchmarkIssue(.inputFailed, sessionIndex: index, iteration: iteration))
                    continue
                }
                await measureInput(
                    session: sessions[index],
                    index: index,
                    iteration: iteration,
                    clock: clock,
                    latencies: &latencies,
                    issues: &issues,
                )
            }
        }
        return latencies
    }

    func sampleProcessTree(
        processTree: BenchmarkProcessTree,
        issues: inout [BenchmarkIssue],
    ) async -> [BenchmarkIdleProcessSample] {
        var samples: [BenchmarkIdleProcessSample] = []
        let sampler = BenchmarkIdleProcessSampler(lister: lifecycleReaper.lister)
        try? await Task.sleep(for: .seconds(runtime.options.idleSettleSeconds))
        for _ in 0 ..< runtime.options.sampleCount {
            do {
                try await samples.append(sampler.sample(
                    benchmarkPID: ProcessInfo.processInfo.processIdentifier,
                    processTree: processTree,
                    windowMilliseconds: runtime.options.idleCPUTimeWindowMilliseconds,
                ))
            } catch {
                issues.append(BenchmarkIssue(.processSampleFailed))
                issues.append(BenchmarkIssue(.processSampleFailure(error)))
                return []
            }
        }
        return samples
    }
}

extension CodexScaleBenchmark {
    func footprintEvidence(
        samples: [BenchmarkIdleProcessSample],
        state: BenchmarkScaleRunState,
    ) -> BenchmarkFootprintEvidence? {
        .summarize(
            samples: samples.map(\.processMemory),
            benchmarkPID: ProcessInfo.processInfo.processIdentifier,
            rootIdentifiers: state.rootIdentifiers,
        )
    }

    /// Returns when the echo was complete. Codex 0.177.4 sometimes draws it in two frames ("M", then
    /// "04_0_0"), so the byte stream never holds the marker in one piece although the screen shows it.
    /// Reading the screen costs milliseconds and would distort the latency. It therefore happens only once
    /// output has paused without a marker, and the time of the last output counts.
    static func waitForMarker(
        _ marker: String,
        in session: SwiftTermSession,
        clock: ContinuousClock,
        timeout: Duration = .seconds(5),
    ) async throws -> ContinuousClock.Instant {
        let deadline = clock.now.advanced(by: timeout)
        var sequence = session.diagnosticOutputSequence
        var uninspectedOutput: ContinuousClock.Instant?
        while clock.now < deadline {
            if session.didSeeDiagnosticOutputMarker {
                return clock.now
            }
            if session.diagnosticOutputSequence != sequence {
                sequence = session.diagnosticOutputSequence
                uninspectedOutput = clock.now
            } else if let output = uninspectedOutput, clock.now - output >= .milliseconds(100) {
                if session.liveScreenText().contains(marker) {
                    return output
                }
                uninspectedOutput = nil
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw BenchmarkMeasurementError.markerTimedOut
    }
}

private extension CodexScaleBenchmark {
    func measureInput(
        session: SwiftTermSession,
        index: Int,
        iteration: Int,
        clock: ContinuousClock,
        latencies: inout [Double],
        issues: inout [BenchmarkIssue],
    ) async {
        let marker = "M04_\(iteration)_\(index)"
        let sent = clock.now
        do {
            session.setDiagnosticOutputMarker(marker)
            try session.send(Data(marker.utf8))
            let echoed = try await Self.waitForMarker(marker, in: session, clock: clock)
            latencies.append(milliseconds(echoed - sent))
            try session.send(Data([0x15]))
            try await Task.sleep(for: .milliseconds(25))
        } catch {
            issues.append(BenchmarkIssue(.inputFailed, sessionIndex: index, iteration: iteration))
        }
    }
}

enum BenchmarkMeasurementError: Error {
    case markerTimedOut
}
