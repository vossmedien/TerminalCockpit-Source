import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import GitHubBoardAdapter
import OrchestrationFeature
import PersistenceAPI

/// Report of a failure source to the board's AC-O2 path, once per event. Not delivered yet means asked again.
@MainActor
final class CockpitBoardFailureLedger {
    static let shared = CockpitBoardFailureLedger()
    /// Ceiling: each unsettled event costs one board read, so a pass reports at most this many; the
    /// settled set lives in memory and a restart re-asks once per stale event (answered `duplicate`).
    static let eventsPerPass = 4
    private var settled: Set<String> = []
    /// When an unsettled event was last asked: the least recently asked go first, so events whose
    /// worker is gone (`deliveryPending`) rotate behind new failures instead of taking every slot.
    private var asked: [String: Date] = [:]

    func pending(
        _ found: [CockpitBoardFailureSources.Found], now: Date = Date(),
    ) -> [CockpitBoardFailureSources.Found] {
        let open = found.enumerated().filter { !settled.contains($0.element.event.eventID) }
            .sorted { lhs, rhs in
                let left = asked[lhs.element.event.eventID] ?? .distantPast
                let right = asked[rhs.element.event.eventID] ?? .distantPast
                return left == right ? lhs.offset < rhs.offset : left < right
            }
            .prefix(Self.eventsPerPass).map(\.element)
        for failure in open {
            asked[failure.event.eventID] = now
        }
        return Array(open)
    }

    func settle(_ eventID: String) {
        settled.insert(eventID)
        asked[eventID] = nil
    }
}

extension CockpitRootView {
    /// The 60 s slot reads the listing, collects proofs, handles failures, intake and housekeeping,
    /// then syncs repositories before the lead watch. Only bindings keep this cadence below 20 % reserve.
    func runBoardSlot() async {
        let full = CockpitBoardReserveGate.shared.admitsFullPass()
        if full {
            await CockpitBoardProjectListing.take(projectController)
            await CockpitBoardComposition.shared.tick()
            await CockpitBoardIntake.shared.prepare()
        }
        await refreshWorkerTileTitlesIfChanged() // TC#227: marks follow a bound ticket's column and a worker's end
        guard let orchestration, CockpitBoardComposition.shared.connectedAdapter != nil else { return }
        await bindAdmittedBoardTickets() // TC#169: tickets admitted by a lead's cockpit_delegate
        guard full else { return }
        await runBoardIntakePass()
        let rows = WorkflowTaskProjectionMemo.make(state: orchestration.state)
        CockpitBoardEvidenceContext.shared.snapshot = CockpitBoardEvidenceSnapshot(
            rows: rows, folders: projectController.listedProjects.map(\.canonicalPath),
            workerPaths: Dictionary(
                workspaceSessions.map { ($0.id.rawValue.uuidString.lowercased(), $0.path) },
                uniquingKeysWith: { first, _ in first },
            ),
        )
        let boardID = CockpitBoardComposition.shared.evidenceBoardID
        let items = CockpitBoardOverviewSource.shared.entries.map(\.item)
        await CockpitBoardComposition.shared.syncEvidence(items: items)
        await runBoardHousekeeping(items: items) // TC#188: closed → done, lost worker → ready, overdue ready
        await reportBoardFailureSources(items: items, rows: rows)
        await syncAndWatchBoardProjects(items: items, boardID: boardID)
    }

    private func syncAndWatchBoardProjects(items: [BoardItem], boardID: UUID?) async {
        // No listing yet (start, failed read): every issue would look missing and every project idle.
        guard CockpitBoardOverviewSource.shared.fetchedAt != nil, !items.isEmpty,
              let boardID, boardID == CockpitBoardComposition.shared.evidenceBoardID,
              let adapter = CockpitBoardComposition.shared.connectedAdapter else { return }
        let projects = await CockpitBoardRepositorySync.shared.projects(adapter: adapter, of: projectController)
        if !CockpitGlobalStopPolicy.shared.isStopped {
            await handleUnverifiableBoardReviews(items: items, projects: projects)
            await CockpitBoardRepositorySync.shared.run(
                adapter: adapter, repositories: projects.map(\.repository), listed: items,
            )
        }
        await runBoardFollowUps(items: items, projects: projects, adapter: adapter) // TC#344: follow-up tickets
        guard adapter === CockpitBoardComposition.shared.connectedAdapter else { return }
        await writeBoardPulse(items: items, projects: projects)
        guard boardID == CockpitBoardComposition.shared.evidenceBoardID else { return }
        await watchIdleBoardProjects(items: items, projects: projects)
    }

    private func reportBoardFailureSources(items: [BoardItem], rows: [WorkflowTaskProjection]) async {
        var found: [CockpitBoardFailureSources.Found] = []
        for item in items where item.binding != nil && [.inArbeit, .abnahme].contains(item.column) {
            guard let binding = item.binding,
                  let row = CockpitBoardDelegationFacts.row(for: binding, in: rows) else { continue }
            found += CockpitBoardFailureSources.found(row: row, reference: item.reference)
        }
        let pending = CockpitBoardFailureLedger.shared.pending(found)
        guard !pending.isEmpty, let observation = try? await DelegationInbox.standard.completionObservation() else {
            return
        }
        for failure in pending {
            guard let item = items.first(where: { $0.reference == failure.event.reference }),
                  let delegation = item.binding?.delegationID else { continue }
            let handback = CockpitBoardDelegationFacts.handback(delegation, in: observation)
            if CockpitBoardFailureSources.leadAlreadyReturned(handback, candidate: failure.candidate) {
                let rounds = await Task.detached {
                    DelegationInbox.standard.sessionReceipt(id: delegation)?.cost?.correctionRounds ?? 0
                }.value
                if let adapter = CockpitBoardComposition.shared.connectedAdapter {
                    _ = try? await BoardWorkflow(board: adapter).mirrorLeadRound(
                        failure.event.reference,
                        rounds: rounds,
                    )
                }
                CockpitBoardFailureLedger.shared.settle(failure.event.eventID)
                continue
            }
            if await reportBoardFailure(failure.event) != .deliveryPending {
                CockpitBoardFailureLedger.shared.settle(failure.event.eventID)
            }
        }
    }
}

/// TC#196, part 1: open issues of a board project's repository join the board in „Briefing“
/// (`BoardRepositorySync`).
/// Budget per pass: one REST read per due repository (every 5 min; an unchanged first page answers 304 and costs
/// nothing), and for at most `BoardRepositorySync.addsPerPass` missing issues two GraphQL calls each (add,
/// status), plus the project's field metadata once per connection. Nothing to add costs no GraphQL point.
/// In-memory only: after a restart each repository is read once in full again.
@MainActor
final class CockpitBoardRepositorySync {
    static let shared = CockpitBoardRepositorySync()

    private var lastRead: [String: Date] = [:]
    private var cache: [String: GitHubRepositoryIssues] = [:]
    /// Added in this run and not yet in the listing.
    private var added = Set<String>()
    private var running = false
    /// The last mapping; read without touching disk on the main thread.
    private(set) var mapped: (at: Date, folders: [String], projects: [CockpitBoardProject])?
    /// Issues whose addition failed on their own, with the time: skipped for `retryAfter`, so one broken issue
    /// does not hold the repository's backlog.
    private var failed: [String: Date] = [:]
    static let retryAfter: TimeInterval = 30 * 60

    /// Cached project for `repository` (including aliases), without touching disk on the main thread.
    func cachedProject(for repository: String) -> PersistedProject? {
        let wanted = repository.lowercased()
        return mapped?.projects.first { entry in
            entry.repository.lowercased() == wanted
                || entry.aliases.contains { $0.lowercased() == wanted }
        }?.project
    }

    /// The allowlisted repositories that belong to a registered project folder (their `origin`, also under an
    /// earlier name), resolved off the main thread at most every `BoardRepositorySync.interval`.
    func projects(
        adapter: GitHubBoardAdapter, of controller: CockpitProjectController, now: Date = Date(),
    ) async -> [CockpitBoardProject] {
        let listed = controller.listedProjects
        let folders = listed.map(\.canonicalPath)
        if let mapped, mapped.folders == folders, now.timeIntervalSince(mapped.at) < BoardRepositorySync.interval {
            return mapped.projects
        }
        var names: [(String, [String])] = []
        for repository in adapter.configuration.allowlist.repositories {
            await names.append((repository, adapter.knownNames(of: repository)))
        }
        let candidates = names
        let found = await Task.detached(priority: .utility) {
            candidates.compactMap { name, aliases in
                CockpitBoardStart.folder(for: name, aliases: aliases, in: folders).map { (name, aliases, $0) }
            }
        }.value
        let projects = found.compactMap { repository, aliases, folder in
            listed.first { $0.canonicalPath == folder }.map {
                CockpitBoardProject(repository: repository, aliases: aliases, project: $0)
            }
        }
        mapped = (now, folders, projects)
        return projects
    }

    func run(adapter: GitHubBoardAdapter, repositories: [String], listed: [BoardItem], now: Date = Date()) async {
        guard !running else { return }
        running = true
        defer { running = false }
        added.subtract(listed.map { BoardRepositorySync.key($0.reference) })
        var budget = BoardRepositorySync.addsPerPass
        let due = BoardRepositorySync.due(
            repositories, lastRead: lastRead, intake: CockpitBoardIntake.defaultIntakeRepository, now: now,
        )
        for repository in due where budget > 0 {
            let name = repository.lowercased()
            do {
                let read = try await adapter.openIssues(of: name, cached: cache[name])
                cache[name] = read
                let open = BoardRepositorySync.missing(
                    open: read.issues.map(\.reference), listed: listed, added: added, limit: .max,
                ).filter { isRetryable($0, now: now) }
                // A backlog larger than this pass's budget is read again (free with 304) in the next slot.
                if open.count <= budget {
                    lastRead[name] = now
                }
                for reference in open.prefix(budget) {
                    guard let issue = read.issues.first(where: { $0.reference == reference }) else { continue }
                    budget -= 1
                    try await add(issue, adapter: adapter, now: now)
                }
            } catch {
                lastRead[name] = now
                CockpitOrchestrationLog.logger.error(
                    "board sync \(name, privacy: .public): \(error.localizedDescription, privacy: .public)",
                )
                if case GitHubBoardError.rateLimited = error {
                    break
                }
            }
        }
    }

    private func isRetryable(_ reference: BoardIssueReference, now: Date) -> Bool {
        failed[BoardRepositorySync.key(reference)].map { now.timeIntervalSince($0) >= Self.retryAfter } ?? true
    }

    /// One addition; a failure of this issue alone parks it for `retryAfter`, a rate limit ends the pass.
    private func add(_ issue: GitHubRepositoryIssue, adapter: GitHubBoardAdapter, now: Date) async throws {
        let key = BoardRepositorySync.key(issue.reference)
        let text = issue.reference.text
        do {
            let placed = try await adapter.addToBoard(issue, column: BoardRepositorySync.column)
            added.insert(key)
            failed[key] = nil
            CockpitOrchestrationLog.logger.notice(
                "board sync: \(text, privacy: .public) \(placed ? "added" : "already on board", privacy: .public)",
            )
        } catch GitHubBoardError.rateLimited {
            throw GitHubBoardError.rateLimited
        } catch {
            failed[key] = now
            CockpitOrchestrationLog.logger.error(
                "board sync \(text, privacy: .public): \(error.localizedDescription, privacy: .public)",
            )
        }
    }
}

/// A board repository with the registered project its folder belongs to; `aliases` are its known names, the
/// current one first (#31).
struct CockpitBoardProject {
    var repository: String
    var aliases: [String]
    var project: PersistedProject
}

/// TC#199: below `lowShare` of a resource's reported limit the slot's full pass (listing, intake, evidence,
/// housekeeping, failure sources, repository sync) runs at most every `lowInterval`; an empty resource holds it
/// until its reset. Bindings of admitted tickets are not gated. Without a reading the normal minute rhythm holds,
/// and a reading whose reset has passed no longer counts.
@MainActor
final class CockpitBoardReserveGate {
    static let shared = CockpitBoardReserveGate()
    static let lowShare = 0.2
    static let lowInterval: TimeInterval = 10 * 60

    private let meter: BoardRateLimitMeter
    private var lastFullPass: Date?

    init(meter: BoardRateLimitMeter = .shared) {
        self.meter = meter
    }

    /// Whether this pass may run in full; a `true` counts as the full pass of `now`.
    func admitsFullPass(now: Date = Date()) -> Bool {
        let current = meter.readings.filter { $0.value.resetAt > now }
        if current.values.contains(where: { $0.remaining == 0 }) {
            return false
        }
        let low = current.compactMap { resource, reading in
            reading.limit.flatMap { $0 > 0 ? (resource, Double(reading.remaining) / Double($0)) : nil }
        }.filter { $0.1 < Self.lowShare }.min { $0.1 < $1.1 }
        if let low {
            if let lastFullPass, now.timeIntervalSince(lastFullPass) < Self.lowInterval {
                return false
            }
            let percent = Int(low.1 * 100)
            CockpitOrchestrationLog.logger.notice(
                "board slot: full pass under low reserve (\(low.0, privacy: .public) \(percent)%)",
            )
        }
        lastFullPass = now
        return true
    }
}
