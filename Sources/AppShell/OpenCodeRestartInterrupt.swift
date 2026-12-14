import CockpitInboxFeature
import Foundation
import OpenCodeAdapter

/// Ends the running OpenCode turns before a planned restart or an orderly quit (K3, 18.11.2026).
///
/// The tile services outlive the app and end at the next launch (`reapOrphanedServices`). A service
/// that ends while it drives a turn leaves that session marked as running, and every server that
/// boots afterwards resumes it in itself: eight foreign tiles ran one worker's conversation after a
/// restart. A turn that was interrupted first is over, so nothing is left to resume, and the next
/// launch continues the worker through its own tile (`restoreOpenCodeSession`, `CockpitTurnContinuation`).
///
/// Every call goes through the tile's own running service and its own registry. Nothing here starts
/// or ends a service: `opencode api` boots a server when none runs, and every boot restarts the
/// turns of all tiles on the account's database (F2, 17.11.2026).
public enum OpenCodeRestartInterrupt {
    /// Upper bound of the pass over the tile services, counted once the login environment is known:
    /// every CLI call ends at this deadline. The whole quit stays inside `CockpitTerminationGate.deadline`.
    public static let timeout: TimeInterval = 8

    /// One tile's own registry, named by its folder alone (`startedTileRegistries` lists them).
    struct Tile: Equatable {
        let name: String
        let accountHome: URL
        let environment: [String: String]
    }

    enum Outcome: Equatable {
        /// The tile's registry names no running service: nothing was called.
        case notRunning
        /// The service runs and drives no session.
        case idle
        /// These sessions were interrupted, and the server drives none any more.
        case interrupted([String])
        /// The registry or the server did not answer, or the server still drove a session at the
        /// deadline: a turn may still run there.
        case unsettled
        /// The tile drove nothing (these sessions were interrupted there, possibly none) but not when the
        /// pass asked it once more at its end: a turn started in between and was interrupted as well,
        /// or the server did not answer any more. Whatever starts turns is still at work.
        case unconfirmed([String])

        /// No turn runs on this tile's server, as far as the pass saw.
        var isSettled: Bool {
            switch self {
            case .notRunning, .idle, .interrupted: true
            case .unsettled, .unconfirmed: false
            }
        }

        /// The sessions the pass interrupted on this tile's server.
        var interruptedSessions: [String] {
            switch self {
            case let .interrupted(sessions), let .unconfirmed(sessions): sessions
            case .notRunning, .idle, .unsettled: []
            }
        }

        /// What became of a settled tile after the pass asked it once more.
        func confirmed(by again: Outcome) -> Outcome {
            switch again {
            case .notRunning: self
            case .idle: self == .notRunning ? .idle : self
            case .interrupted, .unsettled, .unconfirmed:
                .unconfirmed(Set(interruptedSessions + again.interruptedSessions).sorted())
            }
        }
    }

    /// The last step of the app's termination preparation, after it recorded the working sessions for
    /// their continuation: the running turns end, and only then the planned-restart mark is left
    /// (ADR 0059). A pass cut off by the quit deadline or a repeated quit never reaches the mark, and
    /// one that leaves a turn possibly running writes none: the next launch then holds instead of
    /// continuing on its own beside a turn that still runs. `registry` holds the tiles and the native
    /// session each of them is bound to.
    @MainActor
    public static func interruptThenRecordEnd(
        gate: CockpitRecoveryDecisionGate, registry: CockpitWindowRegistry,
    ) async {
        await interruptThenRecordEnd(gate: gate, store: LaunchHoldInbox(inbox: .standard)) {
            await CockpitTerminationGate.step("opencode turns") { await interruptRunningTurns(registry: registry) }
        }
    }

    @MainActor
    static func interruptThenRecordEnd(
        gate: CockpitRecoveryDecisionGate, store: LaunchHoldInbox, pass: @MainActor () async -> Bool,
    ) async {
        guard await pass(), !Task.isCancelled else {
            CockpitOrchestrationLog.logger.notice("planned restart mark withheld: opencode turns not settled")
            return
        }
        CockpitPlannedRestart.recordEnd(gate: gate, store: store)
    }

    /// Only a cockpit that records the working sessions interrupts: an instance refused at the
    /// instance lock has no window and must not end the real run's turns. True when no tile service
    /// is left that may still drive a turn.
    @MainActor
    static func interruptRunningTurns(registry: CockpitWindowRegistry) async -> Bool {
        let records = CockpitTurnContinuation.beforeTermination != nil && ownsAccountHomes()
        let outcomes = await interruptRunningTurns(recordsWorkingSessions: records)
        // Read after the pass: a start observer may have bound its tile's session in the meantime.
        let continuation = continuation(of: outcomes, owners: sessionOwners(registry.workspaceSessions))
        if let line = continuation.unownedLine {
            CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        }
        CockpitTurnContinuation.recordInterrupted(continuation.tiles)
        return settled(outcomes)
    }

    /// The tiles that go on after the restart, and the interrupted sessions no single tile is bound to
    /// (with the number of tiles bound to them).
    struct Continuation: Equatable {
        var tiles: Set<UUID> = []
        var unowned: [String: Int] = [:]

        var unownedLine: String? {
            guard !unowned.isEmpty else { return nil }
            let sessions = unowned.sorted { $0.key < $1.key }.map { "\($0.key) (\($0.value) tiles)" }
            return "opencode interrupted sessions not continued, no single tile is bound to them: "
                + sessions.joined(separator: ", ")
        }
    }

    /// The tiles bound to each native session: a tile's `threadID` is its own OpenCode session.
    static func sessionOwners(_ sessions: [WorkspaceSession]) -> [String: Set<UUID>] {
        sessions.reduce(into: [:]) { owners, session in
            guard let thread = session.threadID else { return }
            owners[thread, default: []].insert(session.id.rawValue)
        }
    }

    /// An interrupted session goes on in the one tile bound to it, never in the tile whose server
    /// drove it: all servers of an account share one session store, and a server that boots resumes
    /// foreign tiles' sessions in itself (`docs/qa/opencode-session-crossbinding-analysis.md`). The
    /// continuation prompt is typed into the tile's own conversation, so the tile of the driving server
    /// would go on with a conversation that never worked. Without exactly one bound tile nobody goes on.
    static func continuation(of outcomes: [String: Outcome], owners: [String: Set<UUID>]) -> Continuation {
        var continuation = Continuation()
        for session in Set(outcomes.values.flatMap(\.interruptedSessions)) {
            let bound = owners[session] ?? []
            if bound.count == 1, let tile = bound.first {
                continuation.tiles.insert(tile)
            } else {
                continuation.unowned[session] = bound.count
            }
        }
        return continuation
    }

    static let dataFolderKey = "TERMINAL_COCKPIT_APP_SUPPORT_PATH"

    /// The account homes always lie below the standard data folder. A candidate or diagnostic instance
    /// started on its own data folder holds its own instance lock and runs beside the installed app:
    /// it must not end that app's turns, so only the instance on the standard folder interrupts.
    static func ownsAccountHomes(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let explicit = environment[dataFolderKey], !explicit.isEmpty else { return true }
        return URL(fileURLWithPath: explicit, isDirectory: true).standardizedFileURL.path
            == OpenCodeSessionSupport.applicationSupport.standardizedFileURL.path
    }

    static func settled(_ outcomes: [String: Outcome]) -> Bool {
        outcomes.values.allSatisfy(\.isSettled)
    }

    /// Tests name the accounts folder, the login environment and the CLI (`.some(nil)`: CLI missing).
    @discardableResult
    static func interruptRunningTurns(
        recordsWorkingSessions: Bool, accountsRoot: URL? = nil, environment: [String: String]? = nil,
        executable: URL?? = nil, timeout: TimeInterval = timeout,
    ) async -> [String: Outcome] {
        guard recordsWorkingSessions else { return [:] }
        let base: [String: String] = if let environment {
            environment
        } else {
            await ClaudeSessionSupport.loginEnvironment()
        }
        // Counted from here: a login environment that had to be read again (its cache lasts 30 minutes)
        // must not use up the time the interrupts need.
        let deadline = Date().addingTimeInterval(timeout)
        let located: URL? = switch executable {
        case let .some(value): value
        case .none: OpenCodeExecutableLocator.locate(environment: base)
        }
        guard let located else { return [:] }
        let root = accountsRoot
            ?? OpenCodeSessionSupport.applicationSupport.appending(path: "Accounts", directoryHint: .isDirectory)
        var outcomes = await round(
            OpenCodeSessionSupport.startedTileRegistries(accountsRoot: root, environment: base),
            executable: located, deadline: deadline,
        )
        // Nothing silences the start observers and goal commands while the tiles are asked: a tile
        // found without a turn early may drive one by the time the last tile is done. So the pass asks
        // every settled tile once more, a service started meanwhile included, and one that drives a
        // turn then or does not answer leaves the pass unsettled.
        let again = OpenCodeSessionSupport.startedTileRegistries(accountsRoot: root, environment: base)
            .filter { outcomes[$0.name]?.isSettled ?? true }
        for (name, second) in await round(again, executable: located, deadline: deadline) {
            outcomes[name] = (outcomes[name] ?? .notRunning).confirmed(by: second)
        }
        let summary = outcomes.filter { $0.value != .notRunning && $0.value != .idle }
            .map { "\($0.key.prefix(6)) \($0.value)" }.sorted().joined(separator: ", ")
        CockpitOrchestrationLog.logger.notice(
            "opencode turns before termination: \(summary.isEmpty ? "none running" : summary, privacy: .public)",
        )
        return outcomes
    }

    /// Every tile beside the others, each through its own registry.
    private static func round(_ tiles: [Tile], executable: URL, deadline: Date) async -> [String: Outcome] {
        await withTaskGroup(of: (String, Outcome).self) { group in
            for tile in tiles {
                group.addTask(priority: .userInitiated) {
                    (tile.name, interrupt(tile, executable: executable, deadline: deadline))
                }
            }
            return await group.reduce(into: [String: Outcome]()) { $0[$1.0] = $1.1 }
        }
    }

    /// Blocking. Interrupts until the tile's server drives no session any more: the interrupt is
    /// accepted before the execution has ended, and a service ending in between would still leave the
    /// session marked as running. A session that starts again in the meantime is interrupted again.
    static func interrupt(_ tile: Tile, executable: URL, deadline: Date) -> Outcome {
        guard Date() < deadline else { return .unsettled }
        // Only a proven running service leads on; `stopped` and an unreadable status call nothing.
        switch OpenCodeServiceCommand.state(
            executable: executable, environment: tile.environment, directory: tile.accountHome,
            timeout: deadline.timeIntervalSinceNow,
        ) {
        case .running: break
        case .stopped: return .notRunning
        case .unknown: return .unsettled
        }
        var interrupted: Set<String> = []
        while Date() < deadline {
            // Nil: the server did not answer in time or unreadably; never read as "none".
            guard let active = OpenCodeActiveSessions.read(
                executable: executable, environment: tile.environment, directory: tile.accountHome,
                deadline: deadline,
            ) else { break }
            if active.isEmpty {
                return interrupted.isEmpty ? .idle : .interrupted(interrupted.sorted())
            }
            for session in active where Date() < deadline {
                OpenCodeSessionInterrupt.stop(
                    sessionID: session, executable: executable, environment: tile.environment,
                    directory: tile.accountHome, timeout: deadline.timeIntervalSinceNow,
                )
                interrupted.insert(session)
            }
            usleep(200_000)
        }
        return .unsettled
    }
}
