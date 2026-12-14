import Foundation
import TerminalSwiftTermAdapter

extension CodexScaleBenchmark {
    func waitForReady(
        sessions: [SwiftTermSession],
        started: [Int: ContinuousClock.Instant],
        clock: ContinuousClock,
    ) async -> BenchmarkReadyResult {
        let deadline = clock.now.advanced(by: .seconds(runtime.options.readyTimeoutSeconds))
        var pending = Set(started.keys)
        var sequences = Dictionary(uniqueKeysWithValues: started.keys.map { ($0, 0) })
        var lastActivity = Dictionary(uniqueKeysWithValues: started.keys.map { ($0, clock.now) })
        var result = BenchmarkReadyResult()
        while !pending.isEmpty, clock.now < deadline {
            let resolved = inspectPending(
                pending,
                sessions: sessions,
                started: started,
                sequences: &sequences,
                lastActivity: &lastActivity,
                clock: clock,
                result: &result,
            )
            pending.subtract(resolved)
            try? await Task.sleep(for: .milliseconds(20))
        }
        for index in pending.sorted() {
            result.issues.append(BenchmarkIssue(.readyTimedOut, sessionIndex: index))
            if result.unclassifiedTUISignals[index] != nil {
                result.issues.append(BenchmarkIssue(.unclassifiedScreen, sessionIndex: index))
            }
        }
        return result
    }
}

struct BenchmarkReadyResult: Sendable {
    var latencies: [Double] = []
    var screenRecognizedLatencies: [Double] = []
    var recognizedIndices: Set<Int> = []
    var readyIndices: Set<Int> = []
    var issues: [BenchmarkIssue] = []
    var unclassifiedTUISignals: [Int: BenchmarkTUISignalEvidence] = [:]
    var observations: [Int: BenchmarkReadinessObservation] = [:]
}

extension BenchmarkReadyResult {
    var screenRecognizedP95: Double? {
        screenRecognizedLatencies.isEmpty ? nil : percentile(screenRecognizedLatencies, fraction: 0.95)
    }

    var orderedUnclassifiedTUISignals: [BenchmarkTUISignalEvidence] {
        unclassifiedTUISignals.keys.sorted().compactMap { unclassifiedTUISignals[$0] }
    }

    var orderedObservations: [BenchmarkReadinessObservation] {
        observations.keys.sorted().compactMap { observations[$0] }
    }
}

private extension CodexScaleBenchmark {
    func inspectPending(
        _ pending: Set<Int>,
        sessions: [SwiftTermSession],
        started: [Int: ContinuousClock.Instant],
        sequences: inout [Int: Int],
        lastActivity: inout [Int: ContinuousClock.Instant],
        clock: ContinuousClock,
        result: inout BenchmarkReadyResult,
    ) -> [Int] {
        pending.compactMap { index in
            guard sessions[index].isRunning else {
                result.issues.append(BenchmarkIssue(.processExitedBeforeReady, sessionIndex: index))
                return index
            }
            let snapshot = sessions[index].liveScreenText()
            let state = BenchmarkTUIScreenClassifier.classify(snapshot)
            let signals = BenchmarkTUIScreenClassifier.signals(snapshot)
            updateActivity(index: index, session: sessions[index], sequences: &sequences, lastActivity: &lastActivity)
            let outputQuiet = lastActivity[index].map { clock.now - $0 >= .seconds(2) } ?? false
            result.observations[index] = BenchmarkReadinessObservation(
                sessionIndex: index, state: state, signals: signals, outputQuiet: outputQuiet,
            )
            if let issue = terminalIssue(state, index: index) {
                result.issues.append(issue)
                return index
            }
            if state == .unclassified {
                result.unclassifiedTUISignals[index] = signals
            } else {
                result.unclassifiedTUISignals.removeValue(forKey: index)
            }
            if state == .authenticatedReady, let start = started[index],
               result.recognizedIndices.insert(index).inserted {
                result.screenRecognizedLatencies.append(milliseconds(clock.now - start))
            }
            guard state == .authenticatedReady,
                  let start = started[index],
                  outputQuiet
            else {
                return nil
            }
            result.latencies.append(milliseconds(clock.now - start))
            result.readyIndices.insert(index)
            return index
        }
    }

    func terminalIssue(_ state: BenchmarkTUIScreenState, index: Int) -> BenchmarkIssue? {
        switch state {
        case .loginRequired: BenchmarkIssue(.loginRequired, sessionIndex: index)
        case .trustRequired: BenchmarkIssue(.trustRequired, sessionIndex: index)
        case .authenticatedReady, .interactiveReady, .unclassified: nil
        }
    }

    func updateActivity(
        index: Int,
        session: SwiftTermSession,
        sequences: inout [Int: Int],
        lastActivity: inout [Int: ContinuousClock.Instant],
    ) {
        guard session.diagnosticOutputSequence != sequences[index] else { return }
        sequences[index] = session.diagnosticOutputSequence
        lastActivity[index] = ContinuousClock.now
    }
}
