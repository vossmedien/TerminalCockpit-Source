import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import GitHubBoardAdapter
import OrchestrationFeature

/// TC#169: the book of tickets admitted for a delegation (`board-lead-bindings.json` in the app support
/// folder) and its binding in the 60 s board slot. Admission reserves a ticket before anything else awaits;
/// the slot writes binding and "In Arbeit" through `BoardWorkflow.start` once the receipt names the worker's
/// session. The book survives a restart, a missing or broken file reads as empty and never holds the slot.
/// TC#202: a lead's decision with `ticket` reserves a delegation that ran unbound (`reserveLate`); the slot binds
/// it the same way, with `BoardStartRule.late` and the worker it ran with.
@MainActor
final class CockpitBoardLeadBindings {
    static let shared = CockpitBoardLeadBindings()

    private(set) var book = BoardLeadReservations()
    private var loaded = false
    private var binding = false
    private var generation = 0
    private let file: URL
    private let writer: Writer

    init(file: URL = OpenCodeSessionSupport.applicationSupport.appending(path: "board-lead-bindings.json")) {
        self.file = file
        writer = Writer(file: file)
    }

    /// Writes snapshots in order; an older one that arrives late is skipped.
    actor Writer {
        let file: URL
        private var written = 0

        init(file: URL) {
            self.file = file
        }

        func write(_ book: BoardLeadReservations, generation: Int) {
            guard generation > written else { return }
            written = generation
            try? book.encoded().write(to: file, options: .atomic)
        }
    }

    func load() async {
        guard !loaded else { return }
        let file = file
        let data = await Task.detached(priority: .utility) { try? Data(contentsOf: file) }.value
        guard !loaded else { return }
        book = BoardLeadReservations.decoded(from: data)
        loaded = true
    }

    func update(_ change: (inout BoardLeadReservations) throws -> Void) rethrows {
        try change(&book)
        generation += 1
        let (snapshot, next, writer) = (book, generation, writer)
        Task.detached(priority: .utility) { await writer.write(snapshot, generation: next) }
    }

    /// Why a click or auto-start may not start this ticket: a lead's order reserved it, or the work in
    /// progress together with unmirrored reservations and in-flight starts fills the WIP limit (TC#312).
    func clickHold(
        _ entry: BoardOverviewEntry, among entries: [BoardOverviewEntry],
        limits: BoardWIPLimitSettings = CockpitBoardWIPLimitStore.load(),
        inFlight: Set<BoardIssueReference> = CockpitBoardStart.inFlight,
        snapshotAt: Date? = CockpitBoardOverviewSource.shared.fetchedAt,
    ) -> String? {
        let reference = entry.item.reference
        if let holder = book.holders(of: reference, for: "", continuing: nil).first {
            return "Für Auftrag \(holder.delegationID) eines Leads reserviert."
        }
        let slots = BoardWIPLimits.countedSlots(
            repository: reference.repository, excluding: [reference.number], items: entries.map(\.item),
            reservations: book, inFlight: inFlight, snapshotAt: snapshotAt, idle: CockpitBoardSlotHolders.idle,
        )
        let limit = limits.limit(forRepository: reference.repository)
        guard case let .wait(reason) = BoardWIPLimits.decide(inProgressInProject: slots, projectLimit: limit)
        else { return nil }
        return reason.text
    }

    /// What each receipt says about its worker, read off the main thread.
    nonisolated static func states(_ ids: [String], inbox: DelegationInbox) async -> [String: BoardLeadStartState] {
        await Task.detached(priority: .utility) {
            Dictionary(ids.compactMap { id in
                inbox.externalReceipt(id: id).map { (id, state(of: $0)) }
            }) { first, _ in first }
        }.value
    }

    nonisolated static func state(of receipt: ExternalDelegationReceipt) -> BoardLeadStartState {
        if let session = receipt.sessionID, [.started, .reported, .ended].contains(receipt.state) {
            return .started(sessionID: session)
        }
        switch receipt.state {
        case .declined, .failedStart, .ended: return .gone
        case .unknown: return .unclear
        default: return .waiting
        }
    }

    /// One pass of the board slot over the unbound reservations.
    func bindAdmitted(
        adapter: GitHubBoardAdapter, inbox: DelegationInbox, openSessions: Set<String>, now: Date = Date(),
        notify: @MainActor (String?, String) -> Void,
    ) async -> Bool {
        await load()
        guard !binding else { return false }
        binding = true
        defer { binding = false }
        let open = book.entries.filter { $0.boundAt == nil }
        guard !open.isEmpty else { return false }
        let states = await Self.states(open.map(\.delegationID), inbox: inbox)
        var bound = false
        for reservation in open {
            let prefix = "[Cockpit] Ticket \(reservation.reference.text) für Auftrag \(reservation.delegationID) "
            switch BoardLeadReservations.step(for: reservation, state: states[reservation.delegationID], now: now) {
            case .keep:
                continue
            case let .drop(notice):
                update { $0.release(reservation.delegationID) }
                if let notice {
                    notify(reservation.lead, prefix + "ist nicht gebunden: " + notice)
                }
            case let .bind(work):
                let board = Board(adapter: adapter, openSessions: openSessions)
                if let refusal = await bind(reservation, work, board: board, now: now) {
                    notify(reservation.lead, prefix + "läuft, ist aber nicht gebunden: " + refusal)
                } else {
                    bound = bound || book.entries.contains { $0.delegationID == work.delegationID && $0.boundAt != nil }
                }
            }
        }
        return bound
    }

    struct Board {
        let adapter: GitHubBoardAdapter
        let openSessions: Set<String>
    }

    /// Nil when bound or to be tried again in the next slot (a passing board failure); else the reason for the
    /// lead, and the reservation is gone: a refusal, a failure no retry changes, or a day of failed retries.
    private func bind(
        _ reservation: BoardLeadReservation, _ work: BoardWorkBinding, board: Board, now: Date,
    ) async -> String? {
        let reference = reservation.reference
        do {
            let body = try await board.adapter.body(of: reference)
            let port = try await CockpitBoardLeadStart.startBoard(
                reference, adapter: board.adapter, openSessions: board.openSessions,
            )
            _ = try await BoardWorkflow(board: port).start(
                reservation.reference, body: body,
                rule: reservation.bindingRule,
                delegations: CockpitStartedDelegation(binding: work),
            )
        } catch let BoardStartRefusal.alreadyBound(held) where held.delegationID == work.delegationID {
            // Bound in an earlier pass whose book write did not land.
        } catch let refusal as BoardStartRefusal {
            update { $0.release(reservation.delegationID, reference: reference) }
            return reservation.bindsLate ? BoardLeadTicket.lateText(of: refusal, reference: reference)
                : BoardLeadTicket.text(of: refusal, reference: reference)
        } catch {
            let expired = now.timeIntervalSince(reservation.admittedAt) > BoardLeadReservations.waitLimit
            guard CockpitBoardLeadStart.isPermanent(error) || expired else {
                CockpitOrchestrationLog.logger.error(
                    "board binding \(reservation.delegationID, privacy: .public) retried: \(error, privacy: .public)",
                )
                return nil
            }
            update { $0.release(reservation.delegationID, reference: reference) }
            return "Board nicht schreibbar (\(error))."
        }
        update { $0.markBound(reservation.delegationID, reference: reference, at: now) }
        CockpitOrchestrationLog.logger.notice(
            "board bound \(work.delegationID, privacy: .public): \(reservation.reference.text, privacy: .public)",
        )
        return nil
    }
}

/// The worker already runs: the board start only writes its binding.
struct CockpitStartedDelegation: BoardDelegationStarting {
    let binding: BoardWorkBinding

    func startDelegation(for _: BoardItem) -> BoardWorkBinding {
        binding
    }
}

extension CockpitRootView {
    /// Called by the board slot (`runBoardSlot`); a lead hears once when its ticket cannot be bound.
    func bindAdmittedBoardTickets() async {
        guard let adapter = CockpitBoardComposition.shared.connectedAdapter else { return }
        let bindings = CockpitBoardLeadBindings.shared
        let open = Set(openSessions().map { $0.id.rawValue.uuidString.lowercased() })
        let bound = await bindings.bindAdmitted(adapter: adapter, inbox: .standard, openSessions: open) { lead, text in
            guard let lead, let id = UUID(uuidString: lead) else { return }
            CockpitWorkerLinks.shared.queue(text, for: SessionID(rawValue: id), sender: .cockpit)
        }
        // TC#199: below 20 % the reserve gate admits this full tick at most every 10 min; bindings are not gated.
        if bound, CockpitBoardReserveGate.shared.admitsFullPass() {
            await CockpitBoardComposition.shared.tick()
        }
    }
}

extension CockpitRootView {
    /// TC#202: checks the ticket a lead's decision binds late and reserves it before the decision is recorded, as
    /// admission does. Nil without `ticket` or when the delegation already holds it; a returned reservation is
    /// released when the decision is not recorded. A project off the board, an unread board, a delegation without
    /// worker session or a ticket the delegation may not take refuse, and nothing is reserved.
    func reserveLateBoardTicket(
        _ input: InboxLeadDecision, of delegationID: String, in project: ProjectID, lead: String,
    ) async throws -> BoardIssueReference? {
        guard let issue = input.boardIssue else { return nil }
        guard let folder = projectController.listedProjects.first(where: { $0.id == project })?.canonicalPath
        else { throw BoardTicketRefusal(BoardLeadTicket.noBoardText) }
        if CockpitBoardComposition.shared.connectedAdapter == nil, CockpitBoardReserveGate.shared.admitsFullPass() {
            await CockpitBoardComposition.shared.tick()
        }
        guard let adapter = CockpitBoardComposition.shared.connectedAdapter,
              let repository = await CockpitBoardLeadStart.repository(ofFolder: folder, adapter: adapter)
        else { throw BoardTicketRefusal(BoardLeadTicket.noBoardText) }
        guard case .started = await CockpitBoardLeadBindings.states([delegationID], inbox: .standard)[delegationID]
        else { throw BoardTicketRefusal("Auftrag \(delegationID) hat keine Worker-Session; nichts zu binden.") }
        let source = CockpitBoardOverviewSource.shared, items = source.entries.map(\.item)
        let unreadable = BoardTicketRefusal("Board gerade nicht lesbar; mit neuer request_id erneut entscheiden.")
        guard source.fetchedAt != nil, let target = try BoardLeadTicket.target(
            issue: issue, waiver: nil, continues: nil, predecessors: [], repository: repository, items: items,
            requireTicket: false,
        ) else { throw unreadable }
        let open = Set(openSessions().map { $0.id.rawValue.uuidString.lowercased() })
        let read: (item: BoardItem, body: String)
        do {
            read = try await CockpitBoardLeadStart.read(target.reference, adapter: adapter, openSessions: open)
        } catch OrchestrationError.unavailable { throw unreadable }
        let bindings = CockpitBoardLeadBindings.shared
        await bindings.load()
        // No await from here to the reservation: main actor, one step, as in admission.
        if CockpitBoardStart.inFlight.contains(where: { BoardLeadReservations.same($0, target.reference) }) {
            throw BoardTicketRefusal("Ticket \(target.reference.text) wird gerade per Klick gestartet.")
        }
        if let refusal = bindings.book.lateRefusal(
            read.item, body: read.body, delegationID: delegationID, items: source.entries.map(\.item),
            limit: CockpitBoardWIPLimitStore.load().limit(forRepository: repository),
            idle: CockpitBoardSlotHolders.idle,
        ) {
            throw BoardTicketRefusal(refusal)
        }
        let held = bindings.book.ticket(of: delegationID) != nil
        try bindings.update { try $0.reserveLate(target.reference, delegationID: delegationID, lead: lead, at: Date()) }
        return held ? nil : target.reference
    }

    /// The text-only path's reservation (else why not), once the caller is the decider's lead; otherwise
    /// neither, and `textOnlyDecision` refuses the caller.
    func textOnlyLateTicket(
        _ input: InboxLeadDecision, controller: OrchestrationController, caller: UUID,
    ) async -> (ticket: BoardIssueReference?, refusal: String?) {
        guard input.boardIssue != nil, input.workPackageID == nil, let id = input.delegationID,
              let decider = Self.textOnlyDecider(id, caller: caller.uuidString),
              controller.projectLead(for: decider.project)?.sessionID.rawValue == caller else { return (nil, nil) }
        do {
            return try await (reserveLateBoardTicket(input, of: id, in: decider.project, lead: caller.uuidString), nil)
        } catch {
            return (nil, (error as? BoardTicketRefusal)?.text ?? error.localizedDescription)
        }
    }

    /// A decision that was not recorded takes its new late reservation back; a binding the slot wrote stays.
    func releaseLateBoardTicket(_ reference: BoardIssueReference?, of delegationID: String) {
        guard reference != nil else { return }
        CockpitBoardLeadBindings.shared.update { $0.release(delegationID) }
    }
}
