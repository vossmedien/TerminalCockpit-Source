import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import MacIntegration

/// TC#175/#177: an intake pass leaves an issue in „Briefing“ and wakes its project's lead once per issue
/// (ADR 0042). An issue transferred out of „Eingang“ is followed to its new reference; one without a readable
/// `LEAD` line gets „Briefing prüfen“. Woken references persist under `wakeHistoryKey` across slots.
enum CockpitBoardIntakeLeadEvents {
    static let wakeHistoryKey = "board-intake-lead-events"
    static let retention: TimeInterval = 7 * 24 * 60 * 60
    static let legacyKey = "board.intake.legacyQuestions.pending"
    static let legacySnapshotKey = "board.intake.legacyQuestions.snapshotTaken"
    static let legacyRetry: TimeInterval = 60 * 60
    static let firstWriteDelay: TimeInterval = 60
    static let maxWriteDelay: TimeInterval = 30 * 60
    static let maxWriteAttempts = 8
    @MainActor private static var unsavedWakes: [URL: Set<String>] = [:]
    @MainActor private static var legacyTriedAt: [String: Date] = [:]
    @MainActor static var leadless: Set<String> = []

    @MainActor
    static func step(
        _ ledger: CockpitBoardIntakeRun.Ledger, items: [BoardItem], now: Date, intakeRepository: String? = nil,
        history: CockpitStateStore? = .standard,
        transferredTo: @MainActor (BoardIssueReference) async throws -> BoardIssueReference? = lookupTransfer,
        receipt: (String) -> ExternalDelegationReceipt?,
        apply: ((BoardIssueReference, BoardColumn) async -> Bool)? = nil,
        wake: (BoardIntakeLeadDecision) async -> Bool,
    ) async -> CockpitBoardIntakeRun.Ledger {
        guard var woken = await Task.detached(operation: { wakeHistory(in: history) }).value else {
            return ledger
        }
        let previousWakes = woken
        woken.formUnion(history.flatMap { unsavedWakes[$0.directory] } ?? [])
        let slot = Slot(
            items: items, now: now, intakeRepository: intakeRepository, listed: Dictionary(
                items.map { ($0.reference.text.lowercased(), $0.reference) }, uniquingKeysWith: { first, _ in first },
            ),
        )
        var next = ledger
        var work: [(id: String, decisions: [[BoardIntakeLeadDecision]])] = []
        var unwritten = Set<String>()
        for (id, pass) in ledger.passes
            .sorted(by: { ($0.value.submittedAt, $0.key) > ($1.value.submittedAt, $1.key) }) {
            guard now.timeIntervalSince(pass.submittedAt) < retention,
                  let found = receipt(id), ![.declined, .failedStart].contains(found.state) else {
                next.passes[id] = nil
                continue
            }
            guard let report = found.report, !report.isStopEndReport else { continue }
            let result = await passWork(
                id, report: report, ledger: &next, slot: slot, transferredTo: transferredTo, apply: apply,
            )
            if result.unwritten {
                unwritten.insert(id)
            }
            work.append((id, result.decisions))
        }
        await settleWork(work, ledger: &next, items: items, unwritten: unwritten, woken: &woken, wake: wake)
        await store(woken, previous: previousWakes, in: history)
        return next
    }

    /// What one slot knows: its listing, also by lowercased reference.
    private struct Slot {
        var items: [BoardItem]
        var now: Date
        var intakeRepository: String?
        var listed: [String: BoardIssueReference]
    }

    /// One reported pass: its exits written (a confirmed transfer leaves in „Briefing“) and its decisions; a
    /// transfer not yet confirmed by the listing, or an exit still to write, keeps the pass (`unwritten`).
    @MainActor
    private static func passWork(
        _ id: String, report: ExternalDelegationReceipt.Report, ledger next: inout CockpitBoardIntakeRun.Ledger,
        slot: Slot, transferredTo: @MainActor (BoardIssueReference) async throws -> BoardIssueReference?,
        apply: ((BoardIssueReference, BoardColumn) async -> Bool)?,
    ) async -> (decisions: [[BoardIntakeLeadDecision]], unwritten: Bool) {
        guard let pass = next.passes[id] else { return ([[], []], false) }
        let batch = await BoardIntake.listedIntakeBatch(
            pass.issues, listed: slot.listed, intakeRepository: slot.intakeRepository,
            transferredTo: transferredTo,
        )
        var unwritten = batch.waiting
        let reportText = report.summary + "\n" + (report.nextStep ?? "")
        var exits = CockpitBoardIntakeRun.exits(in: reportText, batch: batch.references, intakeRepository: nil)
        for reference in batch.transfers where !exits.contains(where: { $0.reference == reference }) {
            exits.append((reference, .briefing))
        }
        if let apply, await !writeExits(
            of: id, exits: exits, into: &next, items: slot.items, now: slot.now, apply: apply,
        ) {
            unwritten = true
        }
        for reference in batch.transfers {
            next.dispatched[reference.text] = slot.now
        }
        let named = BoardIntake.leadDecisions(in: reportText, batch: batch.references)
        let withoutLine = batch.references.filter { reference in
            !batch.transfers.contains(reference)
                || exits.contains { $0.reference == reference && $0.exit == .briefing }
        }
        let abandoned = (next.passes[id] ?? pass).failedWrites?.abandoned.map { ($0.reference, $0.column) } ?? []
        let decisions = BoardIntake.handoffDecisions(
            named, withoutLine: withoutLine, abandoned: abandoned, attempts: maxWriteAttempts,
        )
        return (decisions, unwritten)
    }

    /// Saves the woken references; a failed write keeps the new ones in memory for the next slot.
    @MainActor
    private static func store(_ woken: Set<String>, previous: Set<String>, in history: CockpitStateStore?) async {
        guard woken != previous, let history, let data = try? JSONEncoder().encode(woken.sorted()) else { return }
        let saved = await Task.detached { history.write(data, for: wakeHistoryKey) }.value
        unsavedWakes[history.directory] = saved ? nil : woken.subtracting(previous)
        if !saved {
            CockpitOrchestrationLog.logger.error("board intake: could not store lead-event history")
        }
    }

    @MainActor
    private static func settleWork(
        _ work: [(id: String, decisions: [[BoardIntakeLeadDecision]])], ledger next: inout CockpitBoardIntakeRun.Ledger,
        items: [BoardItem], unwritten: Set<String>, woken: inout Set<String>,
        wake: (BoardIntakeLeadDecision) async -> Bool,
    ) async {
        for phase in 0 ..< 2 {
            for (id, decisions) in work {
                for decision in decisions[phase]
                    where next.passes[id]?.settled.contains(decision.reference.text) == false {
                    let abandoned = Set(next.passes[id]?.failedWrites?.abandoned
                        .map { $0.reference.text.lowercased() } ?? [])
                    if await settles(decision, items: items, abandoned: abandoned, woken: &woken, wake: wake) {
                        next.passes[id]?.settled.append(decision.reference.text)
                    }
                }
            }
        }
        for (id, decisions) in work {
            let settled = next.passes[id]?.settled ?? []
            if decisions.joined().allSatisfy({ settled.contains($0.reference.text) }),
               !unwritten.contains(id) {
                next.passes[id] = nil
            }
        }
    }
}

extension CockpitBoardIntakeLeadEvents {
    @MainActor
    private static func writeExits(
        of id: String, exits: [(reference: BoardIssueReference, exit: CockpitBoardIntakeRun.Exit)],
        into ledger: inout CockpitBoardIntakeRun.Ledger, items: [BoardItem], now: Date,
        apply: (BoardIssueReference, BoardColumn) async -> Bool,
    ) async -> Bool {
        guard let pass = ledger.passes[id] else { return true }
        var done = pass.applied ?? []
        var failures = pass.failedWrites?.pending ?? [:]
        var abandoned = pass.failedWrites?.abandoned ?? []
        var pending = false
        for (reference, exit) in exits where !done.contains(reference.text) {
            guard let column = exit.column else { continue }
            let listed = items.first { $0.reference.text.lowercased() == reference.text.lowercased() }?.column
            if listed == nil || listed == .eingang {
                let failure = failures[reference.text]
                // A slot a moment early still counts: the 60-s timer does not hit `retryAt` to the millisecond.
                if let failure, failure.retryAt.timeIntervalSince(now) > 1 {
                    pending = true
                    continue
                }
                if await !apply(reference, column) {
                    let attempts = (failure?.attempts ?? 0) + 1
                    guard attempts >= maxWriteAttempts else {
                        failures[reference.text] = .init(attempts: attempts, retryAt: now + writeDelay(after: attempts))
                        pending = true
                        continue
                    }
                    CockpitOrchestrationLog.logger.error(
                        "board intake status \(reference.text, privacy: .public): given up after \(attempts) attempts",
                    )
                    abandoned.append(.init(reference: reference, column: column))
                }
            }
            failures[reference.text] = nil
            done.append(reference.text)
        }
        ledger.passes[id]?.applied = done
        let state = CockpitBoardIntakeRun.Ledger.WriteFailures(pending: failures, abandoned: abandoned)
        ledger.passes[id]?.failedWrites = failures.isEmpty && abandoned.isEmpty ? nil : state
        return !pending
    }

    static func writeDelay(after attempts: Int) -> TimeInterval {
        min(firstWriteDelay * pow(2, Double(max(attempts, 1) - 1)), maxWriteDelay)
    }

    @MainActor
    private static func settles(
        _ decision: BoardIntakeLeadDecision, items: [BoardItem], abandoned: Set<String>, woken: inout Set<String>,
        wake: (BoardIntakeLeadDecision) async -> Bool,
    ) async -> Bool {
        let key = decision.reference.text.lowercased()
        guard !woken.contains(key) else { return true }
        let column = items.first { $0.reference.text.lowercased() == key }?.column
        let step: BoardIntakeLeadHandoffStep = abandoned.contains(key) && column == .eingang
            ? .wake : BoardIntake.leadHandoffStep(column: column)
        switch step {
        case .drop: return true
        case .wait: return decision.decision.isEmpty && column == nil
        case .wake:
            guard await wake(decision) else { return false }
            woken.insert(key)
            return true
        }
    }
}

@MainActor
extension CockpitBoardIntakeLeadEvents {
    static func sendLegacyOnce(
        items: [BoardItem], now: Date = Date(), defaults: UserDefaults = .cockpit,
        send: (String, String) async -> Bool,
    ) async {
        guard !items.isEmpty else { return }
        var pending = defaults.dictionary(forKey: legacyKey) as? [String: [String]] ?? [:]
        if !defaults.bool(forKey: legacySnapshotKey) {
            for repository in Set(items.map { $0.reference.repository.lowercased() }) {
                let open = BoardIntake.legacyClarifications(in: items, repository: repository)
                pending[repository] = open.isEmpty ? nil : open.map(\.reference.text)
            }
            defaults.set(true, forKey: legacySnapshotKey)
        }
        for (repository, references) in pending.sorted(by: { $0.key < $1.key }) {
            let open = BoardIntake.legacyClarifications(in: items, repository: repository)
                .filter { references.contains($0.reference.text) }
            if open.isEmpty {
                pending[repository] = nil
                continue
            }
            if let tried = legacyTriedAt[repository], now.timeIntervalSince(tried) < legacyRetry {
                continue
            }
            legacyTriedAt[repository] = now
            if await send(repository, BoardIntake.legacyClarificationEvent(open)) {
                pending[repository] = nil
            }
        }
        defaults.set(pending, forKey: legacyKey)
    }
}

extension CockpitBoardIntakeRun.Ledger {
    struct WriteFailures: Codable, Equatable {
        struct Failure: Codable, Equatable {
            var attempts: Int
            var retryAt: Date
        }

        var pending: [String: Failure] = [:]
        var abandoned: [Abandoned] = []

        struct Abandoned: Codable, Equatable {
            var reference: BoardIssueReference
            var column: BoardColumn
        }
    }
}

extension CockpitRootView {
    func wakeBoardIntakeLead(repository: String, text: String) async -> Bool {
        let aliases = await CockpitBoardComposition.shared.connectedAdapter?.knownNames(of: repository) ?? []
        let projects = projectController.listedProjects
        guard !CockpitGlobalStopPolicy.shared.isStopped,
              let folder = CockpitBoardStart.folder(
                  for: repository, aliases: aliases, in: projects.map(\.canonicalPath),
              ),
              let project = projects.first(where: { $0.canonicalPath == folder }),
              !CockpitScopeStopLatch.shared.isStopped(project: project.id),
              let binding = orchestration?.projectLead(for: project.id),
              let lead = projectLeadSession(binding) else {
            if CockpitBoardIntakeLeadEvents.leadless.insert(repository.lowercased()).inserted {
                CockpitOrchestrationLog.logger.notice("board intake: no lead for \(repository, privacy: .public) yet")
            }
            return false
        }
        CockpitBoardIntakeLeadEvents.leadless.remove(repository.lowercased())
        CockpitWorkerLinks.shared.queue(text, for: lead.id, sender: .cockpit)
        wakeSleepingTargetForDelivery(lead.id)
        CockpitOrchestrationLog.logger.notice("board intake: lead of \(repository, privacy: .public) notified")
        return true
    }
}
