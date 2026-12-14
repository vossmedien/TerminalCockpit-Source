import Foundation
import PerformanceSupport
import TerminalAPI
import TerminalSwiftTermAdapter

@MainActor
struct TerminalBurstBenchmark {
    private let lineCount = 10000
    private let lifecycleReaper: BenchmarkLifecycleReaper
    static let completionMarker = "__M04_BURST_DONE__"

    init(lifecycleReaper: BenchmarkLifecycleReaper = .init()) {
        self.lifecycleReaper = lifecycleReaper
    }

    static func command(lineCount: Int) -> String {
        "/usr/bin/seq 1 \(lineCount) && printf '%s%s%s\\n' '__M04_' 'BURST_' 'DONE__'\n"
    }

    func run() async -> BurstEvidence {
        let monitor = MainThreadHangMonitor()
        let session = SwiftTermSession()
        let clock = ContinuousClock()
        var issues: [BenchmarkIssue] = []
        var markerVisible = false
        var elapsed = 0.0
        var processTree: BenchmarkProcessTree?
        var processTreeFailure: BenchmarkLifecycleFailureCode?
        session.resizeSurface(to: CGSize(width: 900, height: 600))

        do {
            let processIdentifier = try await launch(session)
            do {
                processTree = try await BenchmarkProcessTree.captureKernelBoundRootsEventually(
                    [processIdentifier], expectedExecutablePath: "/bin/zsh",
                )
            } catch {
                processTreeFailure = BenchmarkLifecycleFailureCode(error)
                issues.append(BenchmarkIssue(.processBindingFailed))
                throw error
            }
            try await Task.sleep(for: .milliseconds(200))
            monitor.start()
            let started = clock.now
            markerVisible = try await runBurst(in: session, clock: clock)
            elapsed = milliseconds(clock.now - started)
            try await Task.sleep(for: .milliseconds(50))
        } catch BenchmarkBurstError.markerTimedOut {
            issues.append(BenchmarkIssue(.burstTimedOut))
        } catch {
            issues.append(BenchmarkIssue(.burstFailed))
        }

        monitor.stop()
        let lifecycle = await lifecycleReaper.reap(
            [session], processTree: processTree, captureFailure: processTreeFailure,
        )
        return evidence(
            elapsed: elapsed, markerVisible: markerVisible, monitor: monitor, lifecycle: lifecycle, issues: issues,
        )
    }
}

private extension TerminalBurstBenchmark {
    var command: String {
        Self.command(lineCount: lineCount)
    }

    func launch(_ session: SwiftTermSession) async throws -> Int32 {
        let prepared = try await PreparedTerminalLaunchConfiguration.prepare(configuration())
        try session.start(preparedConfiguration: prepared)
        guard let processIdentifier = session.processIdentifier else {
            throw BenchmarkBurstError.launchFailed
        }
        return processIdentifier
    }

    func configuration() -> TerminalLaunchConfiguration {
        BenchmarkProcessGroupLauncher.wrap(TerminalLaunchConfiguration(
            executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-f"],
            workingDirectory: FileManager.default.temporaryDirectory,
            scrollbackLines: 2000,
        ))
    }

    func evidence(
        elapsed: Double,
        markerVisible: Bool,
        monitor: MainThreadHangMonitor,
        lifecycle: LifecycleEvidence,
        issues: [BenchmarkIssue],
    ) -> BurstEvidence {
        BurstEvidence(
            lineCount: lineCount,
            elapsedMilliseconds: elapsed,
            mainThreadDelayMillisecondsMax: monitor.maximumDelayMilliseconds,
            mainThreadDelaysOver100Milliseconds: monitor.delaysOver100Milliseconds,
            markerVisible: markerVisible,
            lifecycle: lifecycle,
            errors: lifecycle.passed ? issues : issues + [BenchmarkIssue(.lifecycleCleanupFailed)],
        )
    }

    func runBurst(in session: SwiftTermSession, clock: ContinuousClock) async throws -> Bool {
        session.setDiagnosticOutputMarker(Self.completionMarker)
        try session.send(Data(command.utf8))
        return try await waitForMarker(session: session, clock: clock)
    }

    func waitForMarker(session: SwiftTermSession, clock: ContinuousClock) async throws -> Bool {
        let deadline = clock.now.advanced(by: .seconds(20))
        while clock.now < deadline {
            if session.didSeeDiagnosticOutputMarker,
               session.liveScreenText().contains(Self.completionMarker) {
                return true
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw BenchmarkBurstError.markerTimedOut
    }
}

private enum BenchmarkBurstError: Error {
    case launchFailed
    case markerTimedOut
}
