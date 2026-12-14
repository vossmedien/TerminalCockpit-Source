import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation

/// One upkeep step of the `delegation-housekeeping` slot: what it awaits and how long the slot waits.
struct DelegationHousekeepingStep {
    let label: String
    /// Named in the slot's stall log while the step runs and when it overruns its bound.
    let waitReason: String
    var limit: Duration = CockpitDelegationHousekeeping.defaultLimit
    let run: @MainActor () async -> Void
}

@MainActor
enum CockpitDelegationHousekeeping {
    static let slot = "delegation-housekeeping"
    nonisolated static let defaultLimit: Duration = .seconds(8)
    static let abandonAfter: TimeInterval = CockpitQuestionLoop.abandonAfter

    struct Overrun {
        let task: Task<Void, Never>
        let since: Date
        let reason: String
    }

    /// Steps still running past their bound; each is skipped until it ends or is abandoned.
    private(set) static var overrunning: [String: Overrun] = [:]

    @discardableResult
    static func admit(_ name: String = slot, now: Date = Date(), _ work: @escaping @MainActor () async -> Void)
        -> Bool {
        guard CockpitQuestionLoop.slotPolicy.isDue(
            name, cadence: CockpitSlotPolicy.safetyNet, demand: .init(leases: []), held: [], now: now,
        ), CockpitQuestionLoop.runDetached(name, now: now, defersToInteraction: true, work) else { return false }
        CockpitQuestionLoop.slotPolicy.started(name, now: now)
        return true
    }

    static func run(_ steps: [DelegationHousekeepingStep]) async {
        for step in steps {
            await CockpitInteractionQuiet.untilQuiet()
            await run(step)
        }
    }

    /// True when the step finished within its bound.
    @discardableResult
    static func run(_ step: DelegationHousekeepingStep, now: Date = Date()) async -> Bool {
        if let previous = overrunning[step.label] {
            guard now.timeIntervalSince(previous.since) >= abandonAfter else { return false }
            previous.task.cancel()
            overrunning[step.label] = nil
            let message = "housekeeping step \(step.label) abandoned after "
                + "\(Int(now.timeIntervalSince(previous.since)))s, waiting for \(previous.reason)"
            CockpitOrchestrationLog.logger.error("\(message, privacy: .public)")
        }
        CockpitLoopSlotWatchdog.step("\(step.label) (\(step.waitReason))", now: now)
        let own = slot + "/" + step.label
        let task = Task { @MainActor in
            await CockpitLoopSlotWatchdog.$slot.withValue(own) { await step.run() }
            CockpitLoopSlotWatchdog.finished(own)
        }
        guard await !finishes(task, within: step.limit) else { return true }
        let overrun = Overrun(task: task, since: now, reason: step.waitReason)
        overrunning[step.label] = overrun
        let message = "housekeeping step \(step.label) over \(step.limit), waiting for \(step.waitReason); "
            + "the slot goes on"
        CockpitOrchestrationLog.logger.notice("\(message, privacy: .public)")
        Task { @MainActor in
            await task.value
            guard overrunning[step.label]?.since == overrun.since else { return }
            overrunning[step.label] = nil
            let seconds = Int(Date().timeIntervalSince(overrun.since))
            CockpitOrchestrationLog.logger.notice(
                "housekeeping step \(step.label, privacy: .public) finished after \(seconds)s",
            )
        }
        return false
    }

    /// Whether `task` ends within `limit`; it is never cancelled here, only no longer awaited.
    static func finishes(_ task: Task<Void, Never>, within limit: Duration) async -> Bool {
        await withCheckedContinuation { continuation in
            let gate = ResumeOnce(continuation)
            let timer = Task { @MainActor in
                do {
                    try await Task.sleep(for: limit)
                } catch { return }
                gate.resume(false)
            }
            Task { @MainActor in
                await task.value
                timer.cancel()
                gate.resume(true)
            }
        }
    }
}

@MainActor
private final class ResumeOnce {
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Bool) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

extension CockpitRootView {
    /// Upkeep that can await a tile, a worker, a restart or an update for minutes runs in its own
    /// slots, so the intake (`runDelegationCycle`) always reaches new delegations. In build 1614 one
    /// Claude restart that waited ~6 min for its start held the intake twice in a row (log
    /// 23:59:12–00:09:43). The worker and tile steps run in order in one slot, each bounded
    /// (`CockpitDelegationHousekeeping`): one that overruns goes on beside the later steps, whose own
    /// guards (`awaitsWorkerRelaunch`) keep them apart. The CLI updates run independently.
    func scheduleDelegationHousekeeping() {
        CockpitDelegationHousekeeping.admit {
            await CockpitDelegationHousekeeping.run(delegationHousekeepingSteps())
        }
        CockpitQuestionLoop
            .runDetached("claude-cli-updates", defersToInteraction: true) { await restartSessionsOnOutdatedClaude() }
        CockpitQuestionLoop.runDetached("codex-cli-updates", defersToInteraction: true) { await keepCodexUpdated() }
    }

    /// Bounds: 2 × 25 s + 13 × 8 s = 154 s, plus at most 16 × 8 s of quiet waits (the slot's own first),
    /// leaves ~18 s under the 300-s ceiling for main-actor hops; the archive step itself awaits nothing.
    func delegationHousekeepingSteps() -> [DelegationHousekeepingStep] {
        [
            .init(label: "watchParallelWork", waitReason: "Git status of the running checkouts", limit: .seconds(25)) {
                await watchParallelWork()
            },
            .init(label: "followUpLostWorkers", waitReason: "journal and tiles of lost workers", limit: .seconds(25)) {
                await followUpLostWorkers()
            },
            .init(label: "noticeEndedWorkers", waitReason: "end decisions of linked workers") {
                await noticeEndedWorkers()
            },
            .init(label: "closeCompletedSessionTiles", waitReason: "completed session tiles") {
                await closeCompletedSessionTiles()
            },
            .init(label: "closeFinishedWorkerTiles", waitReason: "reported worker tiles") {
                await closeFinishedWorkerTiles()
            },
            .init(label: "closeUnansweredWorkerTiles", waitReason: "unanswered worker tiles") {
                await closeUnansweredWorkerTiles()
            },
            .init(label: "closeGoallessFinishedTiles", waitReason: "finished tiles without a goal") {
                await closeGoallessFinishedTiles()
            },
            .init(label: "closeRestingSessions", waitReason: "resting sessions") { await closeRestingSessions() },
            .init(label: "runTaskArtifactCleanupCycle", waitReason: "task artifact cleanup") {
                await runTaskArtifactCleanupCycle()
            },
            .init(label: "retireStaleLeadLaunchTasks", waitReason: "stale lead launch tasks") {
                await retireStaleLeadLaunchTasks()
            },
            .init(label: "deactivateInactiveTiles", waitReason: "inactive tiles") { await deactivateInactiveTiles() },
            // Moves only, in memory: closed, ended tiles leave the hot list every slot iterates (fix 3).
            .init(label: "archiveIdleClosedSessions", waitReason: "session archive") {
                archiveIdleClosedSessions()
            },
            .init(label: "retireExpiredClosedTiles", waitReason: "expired closed tiles") {
                await retireExpiredClosedTiles()
            },
            .init(label: "releaseIdleProcesses", waitReason: "released and orphaned processes") {
                await releaseIdleProcesses()
            },
        ] + [boardStallStep]
    }

    private var boardStallStep: DelegationHousekeepingStep {
        .init(label: CockpitBoardStallRelease.label, waitReason: "board tickets of stalled workers") {
            await releaseStalledBoardWorkers()
        }
    }
}

@MainActor
enum CockpitBoardStallRelease {
    static let label = "releaseStalledBoardWorkers"

    /// The bound tile as the step reads it: nil when no open session carries the binding.
    struct Tile {
        var status: SessionStatus
        var lastActivityAt: Date
        /// The tile's account has no quota until its reset (`limitSwitchQuotaVerdict` is `.exhausted`).
        var quotaExhausted: Bool
    }

    /// Where the next pass starts among the release candidates (`CockpitBoardStalledWorkers.due`).
    static var cursor = 0
    /// Since when a bound tile shows `limited` or `unavailable`, by lowercased session ID. Kept in memory: after a
    /// restart the 30 minutes of rule 1 begin anew.
    static var stalledSince: [String: Date] = [:]

    nonisolated static func stalls(_ status: SessionStatus) -> Bool {
        status == .limited || status == .unavailable
    }

    /// The worker as `BoardWorkerStall` reads it; records or clears the tile's stall start.
    static func worker(fact: BoardWorkerFact, tile: Tile?, sessionID: String, now: Date) -> BoardWorkerStall.Worker {
        let key = sessionID.lowercased()
        guard let tile else {
            stalledSince[key] = nil
            return .init(fact: fact, tile: nil)
        }
        let since = stalls(tile.status) ? stalledSince[key] ?? now : nil
        stalledSince[key] = since
        return .init(
            fact: fact, tile: .init(stalledSince: since, lastActivityAt: tile.lastActivityAt),
            quotaExhausted: tile.quotaExhausted,
        )
    }

    static func pass(
        items: [BoardItem], starting: [BoardIssueReference], board: any BoardPort, now: Date,
        receipt: (String) async -> ExternalDelegationReceipt?, tile: (BoardWorkBinding) -> Tile?,
        evidence: (BoardItem) async -> BoardEvidence,
    ) async -> CockpitBoardStalledWorkers.Pass {
        let bound = Set(items.compactMap { $0.binding?.sessionID.lowercased() })
        stalledSince = stalledSince.filter { bound.contains($0.key) }
        // Read here, on the main actor, for the tickets this pass examines; the pass gets plain values.
        var workers: [String: BoardWorkerStall.Worker] = [:], proofs: [BoardIssueReference: BoardEvidence] = [:]
        for item in CockpitBoardStalledWorkers.due(items, starting: starting, cursor: cursor) {
            guard let binding = item.binding else { continue }
            let fact = await CockpitBoardHousekeeping.fact(receipt(binding.delegationID))
            workers[binding.delegationID] = worker(
                fact: fact, tile: tile(binding), sessionID: binding.sessionID, now: now,
            )
            proofs[item.reference] = await evidence(item)
        }
        // Never read: `due` picks the same tickets. Were one missing, it would keep its slot.
        let kept = BoardWorkerStall.Worker(fact: .running, tile: .init(lastActivityAt: now))
        let (read, proven) = (workers, proofs)
        let result = await CockpitBoardStalledWorkers.run(
            items: items, starting: starting, cursor: cursor, board: board, now: now,
            worker: { @Sendable binding in read[binding.delegationID] ?? kept },
            evidence: { @Sendable item in proven[item.reference] ?? BoardEvidence() },
        )
        cursor += result.examined
        CockpitBoardIdleReleases.note(at: now, count: result.released)
        return result
    }
}

extension CockpitRootView {
    /// One pass over the listed board, once the sessions are restored: before, every tile would read as gone.
    func releaseStalledBoardWorkers(now: Date = Date()) async {
        let source = CockpitBoardOverviewSource.shared
        guard CockpitDelegationStates.sessionsRestored(now: now), source.fetchedAt != nil,
              let adapter = CockpitBoardComposition.shared.connectedAdapter else { return }
        // A lead's start not bound yet takes its ticket over itself, as in `runBoardHousekeeping`.
        let starting = CockpitBoardLeadBindings.shared.book.entries.filter { $0.boundAt == nil }.map(\.reference)
        let pass = await CockpitBoardStallRelease.pass(
            items: source.entries.map(\.item), starting: starting, board: adapter, now: now,
            receipt: { id in await Task.detached { DelegationInbox.standard.externalReceipt(id: id) }.value },
            tile: { binding in
                // Read per ticket, after the awaits before it; a relaunch may have moved the worker to a new tile.
                let linked = CockpitWorkerLinks.shared.worker(for: binding.delegationID)?.rawValue.uuidString
                let ids = [linked, binding.sessionID].compactMap { $0?.lowercased() }
                return openSessions().first { ids.contains($0.id.rawValue.uuidString.lowercased()) }.map {
                    .init(
                        status: sessionStatus(for: $0), lastActivityAt: $0.displayedActivityAt,
                        quotaExhausted: limitSwitchQuotaVerdict($0.accountID) == .exhausted,
                    )
                }
            },
            evidence: { await CockpitBoardEvidenceCollector().evidence(for: $0) },
        )
        for event in pass.events {
            guard await !wakeBoardIntakeLead(repository: event.repository, text: event.text) else { continue }
            await orchestration?.noteInChat(event.text, visible: true)
        }
    }
}
