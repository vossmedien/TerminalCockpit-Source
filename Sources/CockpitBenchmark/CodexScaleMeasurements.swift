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
            try await waitForMarker(in: session, clock: clock)
            latencies.append(milliseconds(clock.now - sent))
            try session.send(Data([0x15]))
            try await Task.sleep(for: .milliseconds(25))
        } catch {
            issues.append(BenchmarkIssue(.inputFailed, sessionIndex: index, iteration: iteration))
        }
    }

    func waitForMarker(in session: SwiftTermSession, clock: ContinuousClock) async throws {
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            if session.didSeeDiagnosticOutputMarker {
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw BenchmarkMeasurementError.markerTimedOut
    }
}

private enum BenchmarkMeasurementError: Error {
    case markerTimedOut
}
