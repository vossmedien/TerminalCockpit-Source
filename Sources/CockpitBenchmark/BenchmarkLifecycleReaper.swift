import Darwin
import Foundation
import TerminalAPI

protocol BenchmarkProcessSignaling: Sendable {
    func send(_ signal: Int32, to targets: BenchmarkProcessSignalTargets) async
}

struct SystemBenchmarkProcessSignaler: BenchmarkProcessSignaling {
    func send(_ signal: Int32, to targets: BenchmarkProcessSignalTargets) {
        guard signal == SIGTERM || signal == SIGKILL else { return }
        // Signal only concrete, captured PIDs. Each target is revalidated against
        // both its kernel start identity and executable immediately before kill(2).
        // The reaper lists the bound process groups again before the KILL phase,
        // so newly discovered group members are picked up without a broad -PGID kill.
        for process in targets.processes {
            let identifier = process.processIdentifier
            guard identifier > 1,
                  identifier != getpid(),
                  Self.identityMatches(process)
            else {
                continue
            }
            _ = kill(identifier, signal)
        }
    }

    package static func identityMatches(_ process: BenchmarkTrackedProcess) -> Bool {
        BenchmarkProcessStartIdentity.capture(process.processIdentifier) == process.startIdentity
            && BenchmarkProcessExecutablePath.capture(process.processIdentifier) == process.executablePath
    }
}

@MainActor
struct BenchmarkLifecycleReaper {
    let lister: any BenchmarkProcessListing
    let signaler: any BenchmarkProcessSignaling
    let gracePeriod: Duration
    let forcePeriod: Duration

    init(
        lister: any BenchmarkProcessListing = SystemBenchmarkProcessLister(),
        signaler: any BenchmarkProcessSignaling = SystemBenchmarkProcessSignaler(),
        gracePeriod: Duration = .seconds(2),
        forcePeriod: Duration = .seconds(2),
    ) {
        self.lister = lister
        self.signaler = signaler
        self.gracePeriod = gracePeriod
        self.forcePeriod = forcePeriod
    }

    func capture(rootIdentifiers: [Int32]) async throws -> BenchmarkProcessTree {
        do {
            return try await BenchmarkProcessTree.capture(
                roots: rootIdentifiers,
                rows: lister.rows(),
            )
        } catch {
            return try BenchmarkProcessTree.captureKernelBoundRoots(rootIdentifiers)
        }
    }

    func reap(
        _ sessions: [any TerminalSession],
        processTree: BenchmarkProcessTree?,
        captureFailure: BenchmarkLifecycleFailureCode? = nil,
    ) async -> LifecycleEvidence {
        guard let tree = processTree else {
            return await missingTreeEvidence(sessions: sessions, captureFailure: captureFailure)
        }
        do {
            let terminateTargets = try await signalTargets(for: tree)
            let initiallyTracked = tree.initialProcesses.union(terminateTargets.processes)
            await signaler.send(SIGTERM, to: terminateTargets)
            let afterGrace = try await waitForProcesses(tree: tree, timeout: gracePeriod)
            if afterGrace.isEmpty {
                return evidence(
                    tracked: initiallyTracked.count,
                    graceful: initiallyTracked.count,
                    forced: 0,
                    remaining: 0,
                )
            }
            let forceTargets = try await signalTargets(for: tree)
            await signaler.send(SIGKILL, to: forceTargets)
            let afterForce = try await waitForProcesses(tree: tree, timeout: forcePeriod)
            let tracked = initiallyTracked.union(afterGrace).union(forceTargets.processes)
            let graceful = initiallyTracked.subtracting(afterGrace).count
            let forced = tracked.subtracting(afterForce).count - graceful
            return evidence(
                tracked: tracked.count,
                graceful: graceful,
                forced: max(0, forced),
                remaining: afterForce.count,
            )
        } catch {
            await terminateSessionsBestEffort(sessions)
            return evidence(
                tracked: processTree?.initialProcesses.count ?? 0,
                graceful: 0,
                forced: 0,
                remaining: 1,
                failureCode: BenchmarkLifecycleFailureCode(error),
            )
        }
    }
}

private extension BenchmarkLifecycleReaper {
    func waitForProcesses(
        tree: BenchmarkProcessTree,
        timeout: Duration,
    ) async throws -> Set<BenchmarkTrackedProcess> {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var remaining = tree.initialProcesses
        while ContinuousClock.now < deadline {
            remaining = try await matchingProcesses(for: tree)
            if remaining.isEmpty {
                return []
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        return remaining
    }

    /// `ps` can observe a process in the tiny interval before it exits, making the immediately
    /// following kernel identity lookup unavailable. One fresh snapshot distinguishes that normal
    /// exit from a persistent identity failure without ever signaling an unverified process.
    func signalTargets(for tree: BenchmarkProcessTree) async throws -> BenchmarkProcessSignalTargets {
        try await withFreshSnapshot { try tree.signalTargets(in: $0) }
    }

    func matchingProcesses(for tree: BenchmarkProcessTree) async throws -> Set<BenchmarkTrackedProcess> {
        try await withFreshSnapshot { try tree.matchingProcesses(in: $0) }
    }

    func withFreshSnapshot<Result>(
        _ operation: ([BenchmarkProcessRow]) throws -> Result,
    ) async throws -> Result {
        do {
            let rows = try await lister.rows()
            return try operation(rows)
        } catch BenchmarkProcessTreeError.identityUnavailable {
            let rows = try await lister.rows()
            return try operation(rows)
        }
    }

    func missingTreeEvidence(
        sessions: [any TerminalSession],
        captureFailure: BenchmarkLifecycleFailureCode?,
    ) async -> LifecycleEvidence {
        await terminateSessionsBestEffort(sessions)
        return evidence(
            tracked: 0,
            graceful: 0,
            forced: 0,
            remaining: 1,
            failureCode: captureFailure ?? .processTreeMissing,
        )
    }

    func evidence(
        tracked: Int,
        graceful: Int,
        forced: Int,
        remaining: Int,
        failureCode: BenchmarkLifecycleFailureCode? = nil,
    ) -> LifecycleEvidence {
        LifecycleEvidence(
            trackedProcessCount: tracked,
            gracefulExitCount: graceful,
            forcedExitCount: forced,
            remainingProcessCount: remaining,
            failureCode: failureCode,
        )
    }

    func terminateSessionsBestEffort(_ sessions: [any TerminalSession]) async {
        let runningSessions = sessions.filter(\.isRunning)
        runningSessions.forEach { $0.terminate() }
        try? await Task.sleep(for: .milliseconds(250))
        runningSessions.filter(\.isRunning).forEach { $0.forceTerminate() }
        try? await Task.sleep(for: .milliseconds(250))
    }
}

extension BenchmarkLifecycleFailureCode {
    init(_ error: any Error) {
        switch error {
        case BenchmarkProcessTreeError.missingRoot:
            self = .processTreeMissing
        case BenchmarkProcessTreeError.processListCommandFailed:
            self = .processListCommandFailed
        case BenchmarkProcessTreeError.processListParseFailed:
            self = .processListParseFailed
        case BenchmarkProcessTreeError.processIdentityMismatch:
            self = .processIdentityMismatch
        case BenchmarkProcessTreeError.identityUnavailable:
            self = .processIdentityUnavailable
        case BenchmarkProcessTreeError.unsafeProcessGroup:
            self = .unsafeProcessGroup
        case BenchmarkProcessTreeError.wrapperStillExecuting:
            self = .wrapperStillExecuting
        default:
            self = .unexpected
        }
    }
}
