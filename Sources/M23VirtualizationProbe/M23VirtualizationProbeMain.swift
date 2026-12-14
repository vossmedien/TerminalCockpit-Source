import Foundation
import TerminalAPI
import TerminalSwiftTermAdapter

@main
enum M23VirtualizationProbeMain {
    @MainActor
    static func main() async {
        do {
            let options = try M23Options.parse()
            let evidence = await run(visibleRendererCount: options.visibleRendererCount)
            try write(evidence, to: options.outputURL)
            print("M2.3 virtualization probe written: \(options.outputURL.path)")
            if !evidence.passed {
                Foundation.exit(EXIT_FAILURE)
            }
        } catch {
            FileHandle.standardError.write(Data("M2.3 probe failed: \(error.localizedDescription)\n".utf8))
            Foundation.exit(EXIT_FAILURE)
        }
    }

    @MainActor
    private static func run(visibleRendererCount: Int) async -> M23Evidence {
        let sessions = (0 ..< 12).map { _ in SwiftTermSession(rendererInitiallyActive: false) }
        let monitor = M23HangMonitor()
        var errors = [String]()
        monitor.start()
        await start(sessions, errors: &errors)

        let readyCount = await waitUntilReady(sessions, errors: &errors)
        let focusResult = activateVisibleSessions(
            sessions,
            visibleRendererCount: visibleRendererCount,
        )

        let latencies = await measureInput(session: sessions.first, errors: &errors)
        let samples = await sampleProcessMetrics()
        monitor.stop()
        let uniqueProcessCount = Set(sessions.compactMap(\.processIdentifier)).count
        let activeAfter = sessions.count(where: \.isSurfaceActive)
        sessions.forEach { $0.terminate() }

        return M23Evidence(
            generatedAt: Date(),
            sessionCount: sessions.count,
            readySessionCount: readyCount,
            uniqueProcessCount: uniqueProcessCount,
            requestedVisibleRendererCount: visibleRendererCount,
            activeRenderersBeforeFocus: focusResult.activeBefore,
            activeRenderersAfterFocus: activeAfter,
            focusedProcessUnchanged: focusResult.processUnchanged,
            inputLatencyP95Milliseconds: percentile(latencies, fraction: 0.95),
            appRSSKilobytesMax: samples.map(\.rssKilobytes).max() ?? 0,
            appCPUPercentAverage: average(samples.map(\.cpuPercent)),
            mainThreadDelayMillisecondsMax: monitor.maximumDelayMilliseconds,
            mainThreadDelaysOver100Milliseconds: monitor.delaysOver100Milliseconds,
            errors: errors,
        )
    }
}

private extension M23VirtualizationProbeMain {
    @MainActor
    static func start(
        _ sessions: [SwiftTermSession],
        errors: inout [String],
    ) async {
        for (index, session) in sessions.enumerated() {
            do {
                try session.start(configuration: configuration())
                try session.send(Data("printf '__M23_READY_\(index)__\\n'\n".utf8))
                if index < sessions.count - 1 {
                    try await Task.sleep(for: .milliseconds(250))
                }
            } catch {
                errors.append("start[\(index)]: \(error.localizedDescription)")
            }
        }
    }

    @MainActor
    static func activateVisibleSessions(
        _ sessions: [SwiftTermSession],
        visibleRendererCount: Int,
    ) -> (activeBefore: Int, processUnchanged: Bool) {
        let activeBefore = sessions.count(where: \.isSurfaceActive)
        let originalPIDs = sessions.prefix(visibleRendererCount).compactMap(\.processIdentifier)
        sessions.prefix(visibleRendererCount).forEach { $0.setSurfaceActive(true) }
        let currentPIDs = sessions.prefix(visibleRendererCount).compactMap(\.processIdentifier)
        return (activeBefore, originalPIDs.count == visibleRendererCount && currentPIDs == originalPIDs)
    }

    @MainActor
    static func measureInput(session: SwiftTermSession?, errors: inout [String]) async -> [Double] {
        guard let session else { return [] }
        var latencies = [Double]()
        for iteration in 0 ..< 20 {
            let marker = "M23_INPUT_\(iteration)"
            let start = ContinuousClock.now
            do {
                session.setDiagnosticOutputMarker(marker)
                try session.send(Data(marker.utf8))
                try await waitForMarker(session, marker: marker)
                latencies.append(milliseconds(ContinuousClock.now - start))
                try session.send(Data([0x15]))
            } catch {
                errors.append("input[\(iteration)]: \(error.localizedDescription)")
            }
        }
        return latencies
    }

    static func sampleProcessMetrics() async -> [M23ProcessMetric] {
        try? await Task.sleep(for: .seconds(2))
        var samples = [M23ProcessMetric]()
        for _ in 0 ..< 5 {
            if let sample = await M23ProcessMetrics.sample() {
                samples.append(sample)
            }
            try? await Task.sleep(for: .seconds(1))
        }
        return samples
    }

    @MainActor
    static func configuration() -> TerminalLaunchConfiguration {
        TerminalLaunchConfiguration(
            executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-f"],
            workingDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
            scrollbackLines: 2000,
        )
    }

    @MainActor
    static func waitUntilReady(_ sessions: [SwiftTermSession], errors: inout [String]) async -> Int {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            let ready = sessions.indices.count { sessions[$0].snapshotText().contains("__M23_READY_\($0)__") }
            if ready == sessions.count {
                return ready
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let ready = sessions.indices.count { sessions[$0].snapshotText().contains("__M23_READY_\($0)__") }
        errors.append("ready: \(ready)/\(sessions.count)")
        return ready
    }

    @MainActor
    static func waitForMarker(_ session: SwiftTermSession, marker: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            if session.didSeeDiagnosticOutputMarker {
                return
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw M23ProbeError.timeout(marker)
    }

    static func percentile(_ values: [Double], fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, Int((Double(sorted.count - 1) * fraction).rounded(.up)))
        return sorted[index]
    }

    static func average(_ values: [Double]) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return (Double(parts.seconds) + Double(parts.attoseconds) / 1e18) * 1000
    }

    static func write(_ evidence: M23Evidence, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(evidence).write(to: url, options: .atomic)
    }
}
