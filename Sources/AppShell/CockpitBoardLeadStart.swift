import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import GitHubBoardAdapter
import OrchestrationFeature

/// TC#169: a bound lead's `cockpit_delegate` with `ticket` binds that board issue and sets it to "In Arbeit"
/// without a click, on the existing lead path (approval, STOP, project stop, account choice, own worktree).
/// Admission reserves in `CockpitBoardLeadBindings`; the board slot binds and moves via `BoardWorkflow.start`.
/// In a board project a lead request needs `ticket` or "kein Ticket: <Grund>"; other paths stay as they were.
@MainActor
enum CockpitBoardLeadStart {
    /// The allowlisted repository whose `origin` the project folder carries, also under an earlier name (#31).
    static func repository(ofFolder folder: String, adapter: GitHubBoardAdapter) async -> String? {
        var names: [(String, [String])] = []
        for repository in adapter.configuration.allowlist.repositories {
            await names.append((repository, adapter.knownNames(of: repository)))
        }
        let candidates = names
        return await Task.detached(priority: .utility) {
            candidates.first { CockpitBoardStart.folder(for: $0.0, aliases: $0.1, in: [folder]) != nil }?.0
        }.value
    }

    /// Admission before the worker is planned. `repository` nil: the project is not on the board. Reserves the
    /// ticket before the first board read, so a second parallel request on it is refused; then checks column
    /// and briefing (AC-2), the binding (a released one as the click, TC#41), and the WIP limit counting
    /// reservations (§9.4). A refusal releases the reservation; a board that cannot be read now throws
    /// `OrchestrationError.unavailable`, which the lead path defers and retries.
    static func admit(
        _ request: DelegationRequest, repository: String?, lead: String?, adapter: GitHubBoardAdapter?,
        board: CockpitBoardLeadView, bindings: CockpitBoardLeadBindings = .shared,
    ) async throws {
        guard let adapter, let repository else {
            if !request.allBoardIssues.isEmpty {
                throw BoardTicketRefusal(BoardLeadTicket.noBoardText)
            }
            return
        }
        await bindings.load()
        let pendingWave = request.allBoardIssues.isEmpty && request.boardIssueWaiver == nil
            ? bindings.book.pendingWave(request.id) : []
        let waveIssues = request.allBoardIssues.count > 1 ? request.allBoardIssues : pendingWave.map(\.reference.number)
        if waveIssues.count > 1 {
            return try await admitWave(
                request, issues: waveIssues, earlier: pendingWave, repository: repository, lead: lead,
                adapter: adapter, board: board, bindings: bindings,
            )
        }
        try await admitSingle(
            request, repository: repository, lead: lead, adapter: adapter, board: board, bindings: bindings,
        )
    }

    private static func admitSingle(
        _ request: DelegationRequest, repository: String, lead: String?, adapter: GitHubBoardAdapter,
        board: CockpitBoardLeadView, bindings: CockpitBoardLeadBindings,
    ) async throws {
        let earlier = request.boardIssue == nil && request.boardIssueWaiver == nil
            ? bindings.book.pending(request.id) : nil
        guard let (reference, found) = try target(
            request, earlier: earlier, repository: repository, lead: lead, board: board, bindings: bindings,
        ) else { return }
        let acceptance = isAcceptance(request, earlier: earlier.map { [$0] } ?? [])
        let rule = Self.rule(found, acceptance: acceptance)
        if CockpitBoardStart.inFlight.contains(where: { BoardLeadReservations.same($0, reference) }) {
            throw BoardTicketRefusal("Ticket \(reference.text) wird gerade per Klick gestartet.")
        }
        await releaseStaleHolders(of: reference, for: request.id, rule: rule, bindings: bindings)
        let countsWIP = request.dependsOn?.isEmpty != false && !acceptance
        // No await between the WIP check, the holder check and the reservation: main actor, one step (TC#312).
        if countsWIP, board.listed, !continuesInWork(reference, rule: rule, board: board, book: bindings.book) {
            try requireWIPLimit(reference, repository: repository, board: board, bindings: bindings)
        }
        let reservation = BoardLeadReservation(
            delegationID: request.id, reference: reference, continuing: rule.continuing,
            lead: lead, admittedAt: earlier?.admittedAt ?? Date(), acceptance: acceptance ? [] : nil,
        )
        try bindings.update { try $0.reserve(reservation) }
        do {
            try await check(
                reference, rule: rule, delegationID: request.id, repository: repository, adapter: adapter,
                board: board, bindings: bindings, countsWIP: countsWIP,
            )
        } catch {
            if error is BoardTicketRefusal || earlier == nil {
                bindings.update { $0.release(request.id) }
            }
            throw error
        }
    }

    /// The ticket and rule of this request; nil for an unbound start. A request rebuilt for a dependency
    /// wait lacks its ticket fields: its first admission (`earlier`) or its stated escape stands.
    private static func target(
        _ request: DelegationRequest, earlier: BoardLeadReservation?, repository: String, lead: String?,
        board: CockpitBoardLeadView, bindings: CockpitBoardLeadBindings,
    ) throws -> (reference: BoardIssueReference, rule: BoardStartRule)? {
        if let earlier {
            return (earlier.reference, .lead(continuing: earlier.continuing))
        }
        let bare = request.boardIssue == nil && request.boardIssueWaiver == nil
        guard !bare || bindings.book.waived?.contains(request.id) != true else { return nil }
        let items = board.entries.map(\.item)
        let target = try BoardLeadTicket.target(
            issue: request.boardIssue, waiver: request.boardIssueWaiver, continues: request.continues,
            predecessors: BoardLeadTicket.predecessors(of: request.continues, book: bindings.book, items: items),
            repository: repository, items: items, requireTicket: lead != nil,
        )
        if target == nil, request.boardIssueWaiver != nil {
            bindings.update { $0.noteWaiver(request.id) }
        }
        return target
    }

    /// Holders whose delegation was declined, failed or ended without a worker hold nothing.
    static func releaseStaleHolders(
        of reference: BoardIssueReference, for delegationID: String, rule: BoardStartRule,
        bindings: CockpitBoardLeadBindings,
    ) async {
        let holders = bindings.book.holders(of: reference, for: delegationID, continuing: rule.continuing)
        guard !holders.isEmpty else { return }
        let states = await CockpitBoardLeadBindings.states(holders.map(\.delegationID), inbox: .standard)
        for holder in holders where [.gone, .unclear].contains(states[holder.delegationID]) {
            bindings.update { $0.release(holder.delegationID) }
        }
    }

    /// `countsWIP` false for an order waiting on predecessors: the lead planned its sequence, and its wait
    /// must not turn into a refusal while the predecessor still runs.
    private static func check(
        _ reference: BoardIssueReference, rule: BoardStartRule, delegationID: String, repository: String,
        adapter: GitHubBoardAdapter, board: CockpitBoardLeadView, bindings: CockpitBoardLeadBindings,
        countsWIP: Bool,
    ) async throws {
        let (item, body) = try await read(reference, adapter: adapter, openSessions: board.openSessions)
        let rule = await releasingAccepted(rule, item: item, delegationID: delegationID, bindings: bindings)
        if let refusal = rule.refusal(for: item, body: body) {
            throw BoardTicketRefusal(BoardLeadTicket.text(of: refusal, reference: reference))
        }
        // A continuation takes its predecessor's place and counts nothing new, also with its binding released.
        guard countsWIP, !continuesInWork(reference, rule: rule, item: item, board: board, book: bindings.book)
        else { return }
        // The listing is empty until the first board read after a start: no count from it.
        guard board.listed else { throw OrchestrationError.unavailable }
        try requireWIPLimit(reference, repository: repository, board: board, bindings: bindings)
    }

    private static func continuesInWork(
        _ ref: BoardIssueReference, rule: BoardStartRule, item: BoardItem? = nil, board: CockpitBoardLeadView,
        book: BoardLeadReservations,
    ) -> Bool {
        guard let id = rule.continuing else { return false }
        let items = board.entries.map(\.item)
        // Any ticket of a wave predecessor, not only its last one (TC#345).
        let pred = BoardLeadTicket.predecessors(of: id, book: book, items: items)
            .last { BoardLeadReservations.same($0, ref) }
        return (item ?? items.first { BoardLeadReservations.same($0.reference, ref) }).map {
            CockpitBoardSlotHolders.continuesSameTicket(ref, continuing: id, item: $0, predecessorTicket: pred)
        } ?? (pred != nil)
    }

    /// Item and body as a start reads them: a binding released per TC#41 is not on the item. An issue that
    /// is not there is a refusal, any other failure a retry.
    static func read(
        _ reference: BoardIssueReference, adapter: GitHubBoardAdapter, openSessions: Set<String>,
    ) async throws -> (BoardItem, String) {
        do {
            let board = try await startBoard(reference, adapter: adapter, openSessions: openSessions)
            return try await (board.item(reference), adapter.body(of: reference))
        } catch {
            guard isPermanent(error) else { throw OrchestrationError.unavailable }
            throw BoardTicketRefusal("Ticket \(reference.text) ist auf dem Board nicht lesbar: \(error)")
        }
    }

    /// The board a start writes through: hides a released binding (TC#41), else the adapter as it is. Items
    /// are read fresh (TC#182): a Status move in the project alone leaves the issue's ETag, and the
    /// conditional read would answer with the cached column.
    static func startBoard(
        _ reference: BoardIssueReference, adapter: GitHubBoardAdapter, openSessions: Set<String>,
    ) async throws -> any BoardPort {
        let fresh = adapter.freshReads
        do {
            return try await CockpitBoardStaleBinding.released(
                reference, on: fresh, openSessions: openSessions, inbox: .standard,
            ).board
        } catch is CockpitBoardStaleBinding.Held {
            return fresh // the binding holds; `BoardStartRule.refusal` names it
        }
    }

    /// Failures a retry does not change: the issue or its board field is gone, the repository not allowed.
    /// A rate limit (also GraphQL's `RATE_LIMIT`, TC#186) never is: the start waits for the reset.
    nonisolated static func isPermanent(_ error: any Error) -> Bool {
        switch error {
        case BoardPortError.notFound: true
        case let error as GitHubBoardError:
            switch error {
            case .rateLimited: false
            case .issueNotOnBoard, .repositoryNotAllowed, .graphQL, .missingProjectField: true
            case let .http(status): [404, 410].contains(status)
            default: false
            }
        default: false
        }
    }
}

/// What admission reads of the board besides the issue itself.
struct CockpitBoardLeadView {
    var entries: [BoardOverviewEntry]
    /// False until the overview read the board once since the start.
    var listed: Bool
    var limits: BoardWIPLimitSettings
    var openSessions: Set<String>
    var fetchedAt: Date?
}

extension CockpitRootView {
    /// TC#169 admission on the lead path (`lead` set: ticket required in a board project) and the external
    /// path (only a named ticket binds). A lead request in a board project also sends the legacy list once.
    func admitBoardTicket(_ request: DelegationRequest, projectID: ProjectID, lead: SessionID?) async throws {
        guard !request.allBoardIssues.isEmpty || lead != nil,
              let folder = projectController.listedProjects.first(where: { $0.id == projectID })?.canonicalPath
        else { return }
        // TC#303: an external request names no parent, so `admitWorker` leaves its files unchecked.
        if lead == nil, let refusal = boardStartGuard().overlapRefusal(
            folder: folder, files: request.contract?.ownedFiles ?? [], delegation: request.id,
        ) {
            throw BoardTicketRefusal(refusal)
        }
        // Before the first board slot neither adapter nor listing may exist; one slot pass reads both now.
        if CockpitBoardComposition.shared.connectedAdapter == nil {
            await CockpitBoardComposition.shared.tick()
        }
        let adapter = CockpitBoardComposition.shared.connectedAdapter
        var repository: String?
        if let adapter {
            repository = await CockpitBoardLeadStart.repository(ofFolder: folder, adapter: adapter)
        }
        let source = CockpitBoardOverviewSource.shared
        if let lead, let repository {
            CockpitBoardLegacyList.sendOnce(
                repository: repository, projectID: projectID, folder: folder, items: source.entries.map(\.item),
            ) { CockpitWorkerLinks.shared.queue($0, for: lead, sender: .cockpit) }
        }
        let board = CockpitBoardLeadView(
            entries: source.entries, listed: source.fetchedAt != nil, limits: CockpitBoardWIPLimitStore.load(),
            openSessions: Set(openSessions().map { $0.id.rawValue.uuidString.lowercased() }),
            fetchedAt: source.fetchedAt,
        )
        do {
            try await CockpitBoardLeadStart.admit(
                request, repository: repository, lead: lead?.rawValue.uuidString, adapter: adapter, board: board,
            )
        } catch OrchestrationError.unavailable where lead == nil {
            // The external path has no deferral: an honest refusal instead of "orchestrator away".
            throw BoardTicketRefusal("Das Board ist gerade nicht lesbar; Auftrag mit Ticket später erneut senden.")
        }
    }
}

/// Sends `BoardLegacyList` once per project to its lead, on the lead's first request in a board project
/// (also one that is refused). Evidence is the text of the project's delegation receipts (goal, report).
@MainActor
enum CockpitBoardLegacyList {
    private static var running = Set<String>()

    static func sendOnce(
        repository: String, projectID: ProjectID, folder: String, items: [BoardItem],
        defaults: UserDefaults = .cockpit, inbox: DelegationInbox = .standard,
        send: @escaping @MainActor (String) -> Void,
    ) {
        let project = projectID.rawValue.uuidString.lowercased()
        let key = "board.legacyList.sent." + project
        // The board not read yet: no list rather than an empty one marked as sent.
        let listed = items.contains { $0.reference.repository.lowercased() == repository.lowercased() }
        guard !defaults.bool(forKey: key), listed, running.insert(key).inserted else { return }
        Task { @MainActor in
            defer { running.remove(key) }
            let evidence = await Task.detached(priority: .utility) {
                inbox.recentReceipts(limit: 5000).filter { receipt in
                    receipt.projectID?.lowercased() == project || receipt.workingDirectory == folder
                        || receipt.workingDirectory.hasPrefix(folder + "/")
                }
                .map { (id: $0.id, text: [$0.goal, $0.report?.summary].compactMap(\.self).joined(separator: "\n")) }
            }.value
            defaults.set(true, forKey: key)
            let entries = BoardLegacyList.entries(items: items, repository: repository, evidence: evidence)
            if let message = BoardLegacyList.message(repository: repository, entries: entries) {
                send(message)
            }
        }
    }
}
