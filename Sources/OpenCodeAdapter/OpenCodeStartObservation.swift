import Foundation

/// The start observation of an OpenCode worker (K3), in two independent phases:
///
/// 1. **Identity** — wait for the native session and its first message and bind both at once. This is
///    what `cockpit_report` needs, and it must not depend on the goal (review 7, blocker 3).
/// 2. **Goal** — wait for the brief's turn to *complete*, command the plugin's goal once through the
///    worker's own server, and wait for the persisted state. A command is repeated only after its
///    absence is proven, never while the turn still streams (review 8, point 4).
///
/// Extracted from the view so the lab can drive exactly this production path against the real CLI.
/// Bounded: a fixed number of reads, a fixed interval; nothing loops forever.
///
/// A stop ends it (K2, F2): once the calling task is cancelled, or the tile's service that this
/// observation saw running is proven stopped by the home's own registry, no further read, command or
/// retry runs. A read after the stop would boot a new service on the account's shared database, and a
/// command would set a goal for a tile that no longer runs. Every read and command therefore goes only
/// through the service the tile's registry names as running and starts none; while that service is not
/// up, the pass is skipped and counts as an attempt.
public enum OpenCodeStartObservation {
    /// What became of the goal: the persisted state, or the reason it is missing.
    public struct GoalOutcome: Equatable, Sendable {
        public let state: OpenCodeGoalState?
        public let failure: String?

        public init(state: OpenCodeGoalState?, failure: String?) {
            self.state = state
            self.failure = failure
        }

        /// The tile was stopped while its goal was observed: nothing was commanded after the stop and
        /// there is nothing to report.
        public static let stopped = GoalOutcome(state: nil, failure: nil)
    }

    /// Phase 1: the native session and the message that carried the brief. Returns as soon as both
    /// exist; never waits for a goal. Nil also after a stop, without another read.
    public static func identity(
        executable: URL, environment: [String: String], directory: URL, since: Date, brief: String,
        attempts: Int = 40, pollInterval: TimeInterval = 3,
        sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
    ) async -> OpenCodeSessionIdentity? {
        var liveness = OpenCodeTileLiveness(executable: executable, environment: environment, directory: directory)
        return await Self.identity(
            executable: executable, environment: environment, directory: directory, since: since, brief: brief,
            liveness: &liveness, attempts: attempts, pollInterval: pollInterval, sleep: sleep,
        )
    }

    /// Phase 1 with the caller's `liveness`: what it learns (the service ran, the tile stopped) stays
    /// with the caller, so the goal phase recognises a stop too and a nil after a stop is no failure.
    public static func identity(
        executable: URL, environment: [String: String], directory: URL, since: Date, brief: String,
        liveness: inout OpenCodeTileLiveness, attempts: Int = 40, pollInterval: TimeInterval = 3,
        sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
    ) async -> OpenCodeSessionIdentity? {
        for _ in 0 ..< attempts {
            await sleep(pollInterval)
            guard await !liveness.stopped() else { return nil }
            let identity = await Task.detached(priority: .utility) {
                OpenCodeSessionLookup.identityThroughRunningService(
                    executable: executable, environment: environment, directory: directory, since: since,
                    expected: OpenCodeLaunchPlanner.submittedPrompt(brief),
                )
            }.value
            if let identity {
                return identity
            }
        }
        return nil
    }

    /// Phase 2: make the goal exist. The command is queued only after the brief's turn really ended, so
    /// it is not queued behind a running turn and the plugin can persist it in its own turn
    /// (review 6, blocker 1; review 8, point 4). A rejected command, or an accepted one with no
    /// persisted goal after a bounded wait, is repeated once — never more. Nothing here writes
    /// `goals.json` behind the plugin's back. A stop returns `GoalOutcome.stopped` at once.
    public static func goal(
        executable: URL, environment: [String: String], directory: URL, sessionID: String, goal: String,
        home: URL, goalStatePath: URL? = nil,
        turnAttempts: Int = 120, turnInterval: TimeInterval = 5,
        stateAttempts: Int = 60, stateInterval: TimeInterval = 2,
        commandAttempts: Int = 2,
        sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
    ) async -> GoalOutcome {
        var liveness = OpenCodeTileLiveness(executable: executable, environment: environment, directory: directory)
        return await Self.goal(
            executable: executable, environment: environment, directory: directory, sessionID: sessionID,
            goal: goal, home: home, goalStatePath: goalStatePath, liveness: &liveness,
            turnAttempts: turnAttempts, turnInterval: turnInterval, stateAttempts: stateAttempts,
            stateInterval: stateInterval, commandAttempts: commandAttempts, sleep: sleep,
        )
    }

    /// Phase 2 with the `liveness` the identity phase already used, so a service it saw running and
    /// that is stopped now counts as a stop here as well.
    public static func goal(
        executable: URL, environment: [String: String], directory: URL, sessionID: String, goal: String,
        home: URL, goalStatePath: URL? = nil, liveness: inout OpenCodeTileLiveness,
        turnAttempts: Int = 120, turnInterval: TimeInterval = 5,
        stateAttempts: Int = 60, stateInterval: TimeInterval = 2,
        commandAttempts: Int = 2,
        sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
    ) async -> GoalOutcome {
        await Self.goal(
            executable: executable, environment: environment, directory: directory, sessionID: sessionID,
            goal: goal, home: home, goalStatePath: goalStatePath, liveness: &liveness,
            turnAttempts: turnAttempts, turnInterval: turnInterval, stateAttempts: stateAttempts,
            stateInterval: stateInterval, commandAttempts: commandAttempts, goalCommand: nil, sleep: sleep,
        )
    }

    /// Phase 2; a non-nil `goalCommand` replaces the in-process goal command for tests only.
    static func goal(
        executable: URL, environment: [String: String], directory: URL, sessionID: String, goal: String,
        home: URL, goalStatePath: URL? = nil, liveness: inout OpenCodeTileLiveness,
        turnAttempts: Int = 120, turnInterval: TimeInterval = 5,
        stateAttempts: Int = 60, stateInterval: TimeInterval = 2,
        commandAttempts: Int = 2, goalCommand: (@Sendable () -> Bool)?,
        sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
    ) async -> GoalOutcome {
        let turn = await waitForTurnEnd(
            executable: executable, environment: environment, directory: directory, sessionID: sessionID,
            attempts: turnAttempts, interval: turnInterval, liveness: &liveness, sleep: sleep,
        )
        guard turn != .stopped else { return .stopped }
        if let state = await Task.detached(priority: .utility, operation: {
            OpenCodeGoalState.read(home: home, sessionID: sessionID, statePath: goalStatePath)
        }).value {
            return GoalOutcome(state: state, failure: nil)
        }
        var lastAccepted = false
        for commandAttempt in 1 ... max(1, commandAttempts) {
            guard await !liveness.stopped() else { return .stopped }
            lastAccepted = await Task.detached(priority: .utility) {
                goalCommand?() ?? OpenCodeGoalCommand.setThroughRunningService(
                    goal: goal, sessionID: sessionID, executable: executable,
                    environment: environment, directory: directory,
                )
            }.value
            switch await waitForState(
                home: home, sessionID: sessionID, statePath: goalStatePath,
                attempts: stateAttempts, interval: stateInterval, liveness: &liveness, sleep: sleep,
            ) {
            case let .state(state): return GoalOutcome(state: state, failure: nil)
            case .stopped: return .stopped
            case .missing: break
            }
            guard commandAttempt < max(1, commandAttempts) else { break }
        }
        let reason = lastAccepted
            ? "Das Goal wurde angenommen, aber das Plugin hat es nicht gespeichert."
            : "Der Goal-Befehl wurde vom OpenCode-Dienst nicht angenommen."
        return GoalOutcome(
            state: nil,
            failure: "\(reason) Sitzung \(sessionID) läuft ohne natives Goal; "
                + "Bericht und Abnahme bleiben möglich."
                + (turn == .completed ? "" : " Der erste Turn war noch nicht beendet."),
        )
    }

    private enum TurnWait { case completed, timedOut, stopped }

    /// Waits for the brief's turn to really end. A streaming assistant text does not count.
    private static func waitForTurnEnd(
        executable: URL, environment: [String: String], directory: URL, sessionID: String,
        attempts: Int, interval: TimeInterval, liveness: inout OpenCodeTileLiveness,
        sleep: @Sendable (TimeInterval) async -> Void,
    ) async -> TurnWait {
        for _ in 0 ..< max(1, attempts) {
            guard await !liveness.stopped() else { return .stopped }
            let completed = await Task.detached(priority: .utility) {
                guard let data = OpenCodeSessionLookup.exportThroughRunningService(
                    executable: executable, environment: environment, directory: directory, sessionID: sessionID,
                ) else { return false }
                return OpenCodeSessionLookup.hasCompletedTurn(in: data)
            }.value
            if completed {
                return .completed
            }
            await sleep(interval)
        }
        return .timedOut
    }

    private enum StateWait { case state(OpenCodeGoalState), missing, stopped }

    private static func waitForState(
        home: URL, sessionID: String, statePath: URL?,
        attempts: Int, interval: TimeInterval, liveness: inout OpenCodeTileLiveness,
        sleep: @Sendable (TimeInterval) async -> Void,
    ) async -> StateWait {
        for _ in 0 ..< max(1, attempts) {
            await sleep(interval)
            guard await !liveness.stopped() else { return .stopped }
            if let state = await Task.detached(priority: .utility, operation: {
                OpenCodeGoalState.read(home: home, sessionID: sessionID, statePath: statePath)
            }).value {
                return .state(state)
            }
        }
        return .missing
    }
}

/// Whether the observed tile was stopped. Only proof counts: a cancelled calling task, or the home's
/// registry naming no service after this observation saw that service running. A service not yet up
/// at the start, or an unreadable status, keeps the observation going as before, so a normal start
/// is unchanged. Ceiling: a stop before the service was ever seen running is caught only by the
/// task's cancellation. One value is handed from the identity to the goal phase, and `hasStopped`
/// tells the caller that a phase ended because of a stop rather than a failure.
public struct OpenCodeTileLiveness: Sendable {
    let executable: URL
    let environment: [String: String]
    let directory: URL
    private var seenRunning = false
    /// True once `stopped()` proved a stop; a later phase or the caller reads it without another call.
    public private(set) var hasStopped = false

    public init(executable: URL, environment: [String: String], directory: URL) {
        self.executable = executable
        self.environment = environment
        self.directory = directory
    }

    public mutating func stopped() async -> Bool {
        let stopped = await check()
        hasStopped = hasStopped || stopped
        return stopped
    }

    private mutating func check() async -> Bool {
        guard !Task.isCancelled else { return true }
        let executable = executable, environment = environment, directory = directory
        let state = await Task.detached(priority: .utility) {
            OpenCodeServiceCommand.state(executable: executable, environment: environment, directory: directory)
        }.value
        guard !Task.isCancelled else { return true }
        switch state {
        case .running:
            seenRunning = true
            return false
        case .stopped:
            return seenRunning
        case .unknown:
            return false
        }
    }
}
