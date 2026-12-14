import AutomationDomain
import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation

/// TC#188: the board slot's housekeeping, so no ticket hangs. A closed issue outside "Erledigt" moves there; a
/// ticket in "In Arbeit" whose worker is gone (ended, stopped, refused without success) goes back to "Bereit"
/// with a comment and an event for its lead; a "Bereit" ticket nobody started within a day gets its reason as a
/// comment and escalates (TC#255): to its lead, then into the orchestrator's inbox, naming reason, limit and
/// occupancy. At a free slot the overdue ticket that waits longest starts over the "Starten" path, the user's
/// priority first; younger tickets never start on their own (board plan §9).
enum CockpitBoardHousekeeping {
    /// Ceiling: each lost-worker check reads one receipt, each write reads the item again; a pass handles at
    /// most this many of each kind, the rest follows on the next 60 s slot.
    static let itemsPerPass = 6
    /// Before TC#255: the tickets told to their lead once, as a list of `escalationKey`s. Read once into the
    /// ledger as told long ago, so a ticket already reported goes on to the orchestrator's inbox.
    static let escalatedKey = "board.housekeeping.readyEscalated"
    /// The `BoardReadyEscalationLedger`, kept over restarts; only keys of still overdue tickets stay.
    static let ledgerKey = "board.housekeeping.readyEscalation"
    /// When this run last tried an automatic start, per `escalationKey` (TC#255); `.distantFuture` once the
    /// start was refused: not tried again while the ticket stays in this ready period.
    @MainActor static var startTried: [String: Date] = [:]
    /// TC#358: why the automatic start of a ticket was refused, per `escalationKey`; the escalation names it.
    @MainActor static var startRefusal: [String: String] = [:]

    static func loadLedger(_ defaults: UserDefaults = .cockpit) -> BoardReadyEscalationLedger {
        var ledger = defaults.data(forKey: ledgerKey)
            .flatMap { try? JSONDecoder().decode(BoardReadyEscalationLedger.self, from: $0) }
            ?? BoardReadyEscalationLedger()
        for key in defaults.stringArray(forKey: escalatedKey) ?? [] {
            ledger.record(.lead, for: key, at: .distantPast)
        }
        defaults.removeObject(forKey: escalatedKey)
        return ledger
    }

    static func saveLedger(_ ledger: BoardReadyEscalationLedger, _ defaults: UserDefaults = .cockpit) {
        defaults.set(try? JSONEncoder().encode(ledger), forKey: ledgerKey)
    }

    static func fact(_ receipt: ExternalDelegationReceipt?) -> BoardWorkerFact {
        guard let receipt else { return .missing }
        if receipt.isSuperseded, receipt.report.map({ !$0.isStopEndReport }) != true {
            return .ended
        }
        switch receipt.state {
        case .received, .approved, .started, .unknown: return .running
        case .forwarded: return .forwarded
        case .declined: return .declined
        case .ended, .failedStart: return .ended
        case .reported:
            guard let report = receipt.report else { return .ended }
            // A word no outcome knows is no success either; the ticket must not hang on it.
            let outcome = DelegationOutcome(reported: report.outcome) ?? .failure
            return .reported(outcome, stopEnd: report.isStopEndReport)
        }
    }

    /// The closed issues one pass moves to "Erledigt". "Umgesetzt" stays until its journey (TC#223); left in
    /// the batch it would take a slot on every pass and starve the others.
    static func closeOutBatch(_ closed: [BoardItem]) -> ArraySlice<BoardItem> {
        closed.filter { $0.column != .umgesetzt }.prefix(itemsPerPass)
    }

    /// Tickets in "In Arbeit" whose worker the pass checks. A lead's start not bound yet takes its ticket over;
    /// a delivered ticket (label `umgesetzt`) waits only for its journey and is never released (TC#223).
    static func releaseCandidates(_ items: [BoardItem], starting: [BoardIssueReference]) -> [BoardItem] {
        items.filter { item in
            item.column == .inArbeit && item.binding != nil && !item.isDelivered
                && !starting.contains { BoardLeadReservations.same($0, item.reference) }
        }
    }

    static func escalationKey(_ item: BoardItem) -> String {
        item.reference.text.lowercased() + "|" + (BoardReadyEscalation.readySince(item)?.formatted(.iso8601) ?? "")
    }
}

extension CockpitRootView {
    /// One housekeeping pass over the listed `items` (the slot's board read) and the adapter's closed issues.
    func runBoardHousekeeping(items: [BoardItem], now: Date = Date()) async {
        guard let adapter = CockpitBoardComposition.shared.connectedAdapter else { return }
        let workflow = BoardWorkflow(board: adapter)
        for item in await CockpitBoardHousekeeping.closeOutBatch(adapter.closedOutsideDone) {
            do {
                try await workflow.closeOut(item.reference)
            } catch {
                CockpitOrchestrationLog.logger
                    .error("board close-out failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        await alignDeliveredBoardItems(items: items, workflow: workflow)
        // TC#282: which tickets in work still have an active worker; every WIP count reads it.
        let facts = await CockpitBoardSlotHolders.facts(of: items, inbox: .standard)
        CockpitBoardSlotHolders.idle = CockpitBoardSlotHolders.idle(items: items, facts: facts, now: now)
        await releaseLostBoardWorkers(items: items, facts: facts, workflow: workflow, now: now)
        // TC#358: a "Bereit" ticket the briefing gate refuses goes back to "Briefing" before any start or escalation.
        let returned = await returnRefusedReadyTickets(items: items, adapter: adapter)
        await escalateOverdueReadyTickets(
            items: items.filter { !returned.contains($0.reference) }, skipping: returned, board: adapter, now: now,
        )
    }

    private func escalateOverdueReadyTickets(
        items: [BoardItem], skipping returned: Set<BoardIssueReference>, board: any BoardPort, now: Date,
    ) async {
        // No listing (start, failed read): nothing is overdue, and the remembered stages stay as they are.
        guard !items.isEmpty else { return }
        let entries = CockpitBoardOverviewSource.shared.entries.filter { !returned.contains($0.item.reference) }
        let stopped = CockpitGlobalStopPolicy.shared.isStopped, limits = CockpitBoardWIPLimitStore.load()
        let overdue = BoardReadyEscalation.ordered(BoardReadyEscalation.overdue(items, now: now))
        let keys = Set(overdue.map(CockpitBoardHousekeeping.escalationKey))
        CockpitBoardHousekeeping.startTried = CockpitBoardHousekeeping.startTried.filter { keys.contains($0.key) }
        CockpitBoardHousekeeping.startRefusal = CockpitBoardHousekeeping.startRefusal.filter { keys.contains($0.key) }
        let started = startOverdueReadyTicket(entries: entries, stopped: stopped, limits: limits, now: now)
        var ledger = CockpitBoardHousekeeping.loadLedger()
        ledger.retain(keys)
        defer { CockpitBoardHousekeeping.saveLedger(ledger) }
        var byRepository: [String: [BoardItem]] = [:]
        for item in overdue where !started.contains(item.reference)
            && !CockpitBoardStart.inFlight.contains(item.reference) {
            let key = CockpitBoardHousekeeping.escalationKey(item)
            guard ledger.due(key, hasLead: true, now: now) != nil else { continue }
            byRepository[item.reference.repository, default: []].append(item)
        }
        for (repository, due) in byRepository.sorted(by: { $0.key < $1.key }) {
            // TC#300: stopped projects never wake their lead or escalate overdue ready tickets.
            if stopped || isBoardRepositoryStopped(repository) {
                continue
            }
            // The slots the start check counts (`BoardWIPLimits.counts`): only active workers (TC#277, TC#282).
            let running = items.filter {
                BoardWIPLimits.counts($0, idle: CockpitBoardSlotHolders.idle)
                    && $0.reference.repository.lowercased() == repository.lowercased()
            }.map(\.reference.number).sorted()
            let occupancy = BoardWIPLimits.occupancy(
                running: running, limit: limits.limit(forRepository: repository),
            )
            let reasoned = due.prefix(CockpitBoardHousekeeping.itemsPerPass).map { item in
                (item: item, reason: Self.overdueReason(
                    item, entries: entries, stopped: stopped,
                    projectStopped: isBoardRepositoryStopped(item.reference.repository), limits: limits,
                ))
            }
            await escalate(
                Array(reasoned), repository: repository, occupancy: occupancy, board: board, ledger: &ledger, now: now,
            )
        }
    }

    /// One repository's due tickets: those new to the escalation get the comment and their lead's note; without a
    /// lead, and for those whose lead did not act within the grace, an entry in the orchestrator's inbox.
    private func escalate(
        _ due: [(item: BoardItem, reason: String)], repository: String, occupancy: String, board: any BoardPort,
        ledger: inout BoardReadyEscalationLedger, now: Date,
    ) async {
        var toLead: [(item: BoardItem, reason: String)] = [], toInbox: [(item: BoardItem, reason: String)] = []
        for entry in due {
            let key = CockpitBoardHousekeeping.escalationKey(entry.item)
            guard ledger.due(key, hasLead: true, now: now) == .lead else {
                toInbox.append(entry)
                continue
            }
            // The comment is best effort: a locked issue must not keep the ticket from its lead and the inbox.
            let comment = BoardReadyEscalation.comment(
                for: entry.item, reason: entry.reason,
                startRefused: CockpitBoardHousekeeping.startRefusal[key] != nil,
            )
            try? await board.comment(on: entry.item.reference, text: comment)
            toLead.append(entry)
        }
        if !toLead.isEmpty {
            let text = BoardReadyEscalation.leadText(toLead, occupancy: occupancy)
            if await wakeBoardIntakeLead(repository: repository, text: text) {
                for entry in toLead {
                    ledger.record(.lead, for: CockpitBoardHousekeeping.escalationKey(entry.item), at: now)
                }
                let count = toLead.count
                CockpitOrchestrationLog.logger.notice(
                    "board ready overdue: lead of \(repository, privacy: .public) told (\(count, privacy: .public))",
                )
            } else {
                toInbox = toLead + toInbox
            }
        }
        guard !toInbox.isEmpty else { return }
        for key in await postReadyInboxEntry(toInbox, repository: repository, occupancy: occupancy, now: now) {
            ledger.record(.inbox, for: key, at: now)
        }
    }

    /// The orchestrator's inbox entry for tickets no lead acted on, also said in its chat; returns their keys.
    private func postReadyInboxEntry(
        _ overdue: [(item: BoardItem, reason: String)], repository: String, occupancy: String, now: Date,
    ) async -> [String] {
        let ticketKeys = overdue.map { CockpitBoardHousekeeping.escalationKey($0.item) }
        let title = BoardReadyEscalation.inboxTitle(repository)
        let body = BoardReadyEscalation.inboxBody(overdue, occupancy: occupancy)
        CockpitFinishedWork.completions.append(InboxEvent(
            id: "board-ready-overdue|" + ticketKeys.sorted().joined(separator: ","), kind: .failure, status: .failed,
            title: title, body: body, source: InboxSource(label: repository), createdAt: now,
        ))
        await orchestration?.noteInChat(title + "\n" + body, visible: true)
        CockpitOrchestrationLog.logger.notice(
            "board ready overdue: inbox entry for \(ticketKeys.joined(separator: ","), privacy: .public)",
        )
        return ticketKeys
    }

    /// The start check's reason without the row's overdue mark, as the escalation names it.
    private static func overdueReason(
        _ item: BoardItem, entries: [BoardOverviewEntry], stopped: Bool, projectStopped: Bool,
        limits: BoardWIPLimitSettings,
    ) -> String {
        // TC#358: a refused automatic start names its own reason, not "startet beim nächsten freien Platz".
        if let refused = CockpitBoardHousekeeping.startRefusal[CockpitBoardHousekeeping.escalationKey(item)] {
            return refused
        }
        guard let entry = entries.first(where: { $0.item.reference == item.reference }) else {
            return BoardReadyHold.noStarter
        }
        let refusal = CockpitBoardStart.disabledReason(
            for: entry, among: entries, stopped: stopped, projectStopped: projectStopped, limits: limits,
        )
        let limit = limits.limit(forRepository: item.reference.repository)
        return BoardReadyHold.reason(
            for: entry, among: entries, refusal: refusal, limit: limit, now: nil, idle: CockpitBoardSlotHolders.idle,
        ) ?? BoardReadyHold.noStarter
    }

    /// TC#255: at a free slot the overdue ticket that waits longest starts over the button's own path; not
    /// while the launch hold stands. The started references are left out of this pass's escalation.
    private func startOverdueReadyTicket(
        entries: [BoardOverviewEntry], stopped: Bool, limits: BoardWIPLimitSettings, now: Date,
    ) -> Set<BoardIssueReference> {
        guard !recoveryDecisionGate.holdsAutomaticWork else { return [] }
        let tried = CockpitBoardHousekeeping.startTried
        let starts = BoardReadyEscalation.starts(entries.map(\.item), now: now) { item in
            entries.first { $0.item.reference == item.reference }.map {
                CockpitBoardStart.disabledReason(
                    for: $0, among: entries, stopped: stopped,
                    projectStopped: isBoardRepositoryStopped(item.reference.repository), limits: limits,
                ) // TC#303: a stopped project's ticket does not start automatically
            } ?? BoardReadyHold.noStarter
        } pending: { item in
            CockpitBoardStart.inFlight.contains(item.reference)
                || tried[CockpitBoardHousekeeping.escalationKey(item)]
                .map { $0 != .distantFuture && now.timeIntervalSince($0) < BoardReadyEscalation.startRetry } == true
        } done: { tried[CockpitBoardHousekeeping.escalationKey($0)] == .distantFuture }
            .compactMap { item in entries.first { $0.item.reference == item.reference } }
        for entry in starts {
            let reference = entry.item.reference.text, key = CockpitBoardHousekeeping.escalationKey(entry.item)
            CockpitBoardHousekeeping.startTried[key] = now
            CockpitOrchestrationLog.logger.notice("board ready overdue: starting \(reference, privacy: .public)")
            Task {
                let result = await startBoardIssue(entry)
                if case let .refused(reason) = result {
                    CockpitBoardHousekeeping.startTried[key] = .distantFuture
                    CockpitBoardHousekeeping.startRefusal[key] = reason
                }
                let outcome = switch result {
                case .started: "started"
                case .alreadyRunning: "alreadyRunning"
                case let .refused(reason): "refused(\"\(reason)\")"
                }
                CockpitOrchestrationLog.logger.notice(
                    "board ready overdue: \(reference, privacy: .public) start: \(outcome, privacy: .public)",
                )
            }
        }
        return Set(starts.map(\.item.reference))
    }

    /// To the repository's lead (woken first, ADR 0042); without one into the orchestrator's chat.
    func reportBoardEvent(repository: String, text: String) async {
        if await wakeBoardIntakeLead(repository: repository, text: text) {
            return
        }
        await orchestration?.noteInChat(text, visible: true)
    }
}
