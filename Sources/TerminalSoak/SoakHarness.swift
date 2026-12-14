import Foundation
import TerminalAPI
import TerminalSwiftTermAdapter

struct SoakBurstResult {
    let burstMilliseconds: Double
    let replayMilliseconds: Double
    let retainedBytes: Int
    let capacityBytes: Int
    let errors: [String]
}

@MainActor
struct SoakHarness {
    let options: SoakOptions

    func startSessions() -> ([SwiftTermSession], [SoakEventRecorder], [String]) {
        let sessions = (0 ..< options.sessionCount).map { _ in
            SwiftTermSession(rendererInitiallyActive: false)
        }
        let recorders = sessions.map { _ in SoakEventRecorder() }
        var errors: [String] = []

        for (index, session) in sessions.enumerated() {
            session.delegate = recorders[index]
            session.resizeSurface(to: Self.sizes[index % Self.sizes.count])
            do {
                try session.start(configuration: configuration())
            } catch {
                errors.append("launch[\(index)]: \(error.localizedDescription)")
            }
        }
        sessions.first?.setSurfaceActive(true)
        return (sessions, recorders, errors)
    }

    func prepareShells(_ sessions: [SwiftTermSession]) async -> [String] {
        var errors: [String] = []
        for (index, session) in sessions.enumerated() where session.isRunning {
            do {
                try session.send(Data("stty -echo\n".utf8))
            } catch {
                errors.append("shell[\(index)]: \(error.localizedDescription)")
            }
        }
        try? await Task.sleep(for: .milliseconds(250))
        return errors
    }

    func switchRenderers(_ sessions: [SwiftTermSession]) -> (count: Int, maximumActive: Int, errors: [String]) {
        guard !sessions.isEmpty else { return (0, 0, ["renderer: no sessions"]) }
        let processIdentifiers = sessions.map(\.processIdentifier)
        var completed = 0
        var maximumActive = sessions.count(where: \.isSurfaceActive)
        var errors: [String] = []

        for switchIndex in 0 ..< options.rendererSwitchCount {
            let focusedIndex = switchIndex % sessions.count
            for (index, session) in sessions.enumerated() {
                session.setSurfaceActive(index == focusedIndex)
            }
            let activeCount = sessions.count(where: \.isSurfaceActive)
            maximumActive = max(maximumActive, activeCount)
            if activeCount != 1 {
                errors.append("renderer[\(switchIndex)]: \(activeCount) active")
            }
            completed += 1
        }
        if processIdentifiers != sessions.map(\.processIdentifier) {
            errors.append("renderer: PTY identity changed while switching")
        }
        return (completed, maximumActive, errors)
    }

    func resize(_ session: SwiftTermSession, index: Int) {
        session.resizeSurface(to: Self.sizes[index % Self.sizes.count])
    }

    func runBurst(
        session: SwiftTermSession?,
        clock: ContinuousClock,
    ) async -> SoakBurstResult {
        guard let session else {
            return SoakBurstResult(
                burstMilliseconds: 0,
                replayMilliseconds: 0,
                retainedBytes: 0,
                capacityBytes: 0,
                errors: ["burst: no session"],
            )
        }
        var errors: [String] = []
        let burstMarker = "__M81_BURST_DONE__"
        let burstStart = clock.now
        do {
            session.setDiagnosticOutputMarker(burstMarker)
            try session.send(Data(
                "/usr/bin/seq 1 \(options.burstLineCount); printf '__M81_%s\\n' 'BURST_DONE__'\n".utf8,
            ))
            try await waitFor(marker: burstMarker, in: session, clock: clock)
        } catch {
            errors.append("burst: \(error.localizedDescription)")
        }
        let burstMilliseconds = milliseconds(clock.now - burstStart)

        let replayMarker = "__M81_REPLAY_DONE__"
        let replayStart = clock.now
        do {
            session.setDiagnosticOutputMarker(replayMarker)
            try session.send(Data(replayCommand().utf8))
            try await waitFor(marker: replayMarker, in: session, clock: clock)
        } catch {
            errors.append("replay: \(error.localizedDescription)")
        }
        return SoakBurstResult(
            burstMilliseconds: burstMilliseconds,
            replayMilliseconds: milliseconds(clock.now - replayStart),
            retainedBytes: session.diagnosticReplayByteCount,
            capacityBytes: session.diagnosticReplayByteCapacity,
            errors: errors,
        )
    }

    func warmScrollbacks(
        _ sessions: [SwiftTermSession],
        clock: ContinuousClock,
    ) async -> [String] {
        var errors: [String] = []
        for (index, session) in sessions.enumerated() where session.isRunning {
            let marker = "__M81_WARM_\(index)_DONE__"
            do {
                session.setDiagnosticOutputMarker(marker)
                let command = "/usr/bin/seq 1 \(options.scrollbackWarmupLineCount); " +
                    "printf '__M81_WARM_\(index)_%s\\n' 'DONE__'\n"
                try session.send(Data(command.utf8))
                try await waitFor(marker: marker, in: session, clock: clock)
            } catch {
                errors.append("scrollback-warmup[\(index)]: \(error.localizedDescription)")
            }
        }
        return errors
    }

    func stopSessions(
        _ sessions: [SwiftTermSession],
        recorders: [SoakEventRecorder],
        clock: ContinuousClock,
    ) async -> [String] {
        for session in sessions where session.isRunning {
            do {
                try session.send(Data("exit\n".utf8))
            } catch {
                session.terminate()
            }
        }
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            if recorders.allSatisfy(\.didTerminate) {
                return []
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        sessions.filter(\.isRunning).forEach { $0.forceTerminate() }
        let forceDeadline = clock.now.advanced(by: .seconds(5))
        while clock.now < forceDeadline {
            if recorders.allSatisfy(\.didTerminate) {
                return []
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return recorders.indices
            .filter { !recorders[$0].didTerminate }
            .map { "termination[\($0)]: callback timed out" }
    }

    func waitFor(marker: String, in session: SwiftTermSession, clock: ContinuousClock) async throws {
        let deadline = clock.now.advanced(by: .seconds(20))
        while clock.now < deadline {
            if session.didSeeDiagnosticOutputMarker {
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw SoakTimeoutError.marker(marker)
    }

    private func configuration() -> TerminalLaunchConfiguration {
        TerminalLaunchConfiguration(
            executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-f"],
            workingDirectory: FileManager.default.temporaryDirectory,
            scrollbackLines: 2000,
        )
    }

    private func replayCommand() -> String {
        let outputLine = String(repeating: "X", count: 255)
        return "/usr/bin/yes '\(outputLine)' | /usr/bin/head -c \(options.replayStressBytes); " +
            "printf '\\n__M81_%s\\n' 'REPLAY_DONE__'\n"
    }

    private func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return (Double(components.seconds) + Double(components.attoseconds) / 1e18) * 1000
    }

    private static let sizes = [
        CGSize(width: 640, height: 360),
        CGSize(width: 900, height: 600),
        CGSize(width: 1200, height: 720),
        CGSize(width: 520, height: 320),
    ]
}
