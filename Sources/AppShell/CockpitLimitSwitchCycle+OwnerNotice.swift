import BoardFeature
import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import UsageFeature

/// Where the quota wait note and its ticket comment go; tests pass their own, the app the shared ones.
@MainActor
struct QuotaWaitPorts {
    var links: CockpitWorkerLinks
    var inbox: DelegationInbox
    var journal: NativeInstructionJournal
    var bindings: CockpitBoardLeadBindings
    /// The connected board; nil without a valid `board.json`, and then no ticket hears of the wait.
    var board: (any BoardPort)?
    /// The board as last read: a ticket bound by a click start is not in the lead's binding book, and a
    /// binding the board moved on overrides the book.
    var items: [BoardItem] = []
    /// Episodes whose ticket comment went out; survives a restart, unlike the in-memory limit episode.
    var defaults: UserDefaults

    static func live() -> QuotaWaitPorts {
        .init(
            links: .shared, inbox: .standard, journal: .shared, bindings: .shared,
            board: CockpitBoardComposition.shared.connectedAdapter,
            items: CockpitBoardOverviewSource.shared.entries.map(\.item), defaults: .cockpit,
        )
    }
}

extension CockpitRootView {
    /// A worker held at its account's limit with no other account or model to take it tells its owner at
    /// once (TC#29: six OpenCode workers stood 25 min at "Nutzungslimit erreicht", the lead heard nothing and
    /// delegated the same work twice). Its lead (the linked parent, else the project's running lead) gets one
    /// note per episode with the reason, the held files and that the tile continues by itself once an account
    /// has quota again (limited-goal resume, TC#117/TC#140): a waiting reason, not a reason to delegate anew.
    /// A worker bound to a board ticket also leaves the wait on that ticket as one comment per episode (TC#29,
    /// lead's cut 5.12.2026): no status and no label, the ticket stays "In Arbeit".
    @discardableResult
    func notifyOwnerOfQuotaWait(
        _ session: WorkspaceSession, reason: String, now: Date = Date(), ports: QuotaWaitPorts? = nil,
    ) -> Task<Void, Never>? {
        let ports = ports ?? .live()
        // Only a delegated worker owes its lead an answer; a user's or chat tile has no owner to tell.
        guard let link = ports.links.links[session.id] else { return nil }
        let episode = Self.quotaWaitNoteID(session.id, account: session.accountID, now: now)
        let owner = workspaceSessions.first { $0.id == link.parent } ?? runningProjectLead(of: session.projectID)
        let note = owner.flatMap { owner in
            owner.id == session.id ? nil : SessionNoteRequest(
                id: episode, senderID: session.id.rawValue.uuidString, targetID: owner.id.rawValue.uuidString,
                text: Self.quotaWaitNote(
                    session: session.session, account: session.account, reason: reason,
                    delegation: link.delegationID, files: link.contract?.ownedFiles ?? [],
                ),
                hints: .init(
                    sessionID: session.id.rawValue.uuidString, processAncestors: [],
                    accountID: session.accountID.rawValue.uuidString, workingDirectory: session.path,
                ),
            )
        }
        return Task {
            if let note {
                await Self.deliverQuotaWaitNote(note, ports: ports)
            }
            // The ticket hears of the wait whether or not an owner is there to tell.
            guard let board = ports.board,
                  let ticket = await Self.quotaWaitTicket(of: link.delegationID, ports: ports),
                  Self.claimQuotaWaitComment(episode, defaults: ports.defaults) else { return }
            await Self.commentQuotaWait(Self.quotaWaitComment, on: ticket, board: board)
        }
    }

    /// TC#244: a relaunch the superseded lock refused tells the replaced delegation's lead (its linked parent, else
    /// the project's running lead) once per delegation and successor, with the reason, through the same note path as
    /// the
    /// quota wait. Only the running app tells: a test's root has no workspace bootstrap and writes nothing.
    func notifyOwnerOfSupersededRelaunch(_ session: WorkspaceSession, entry: CockpitSupersededGuard.Entry) {
        let episode = CockpitSupersededGuard.episodeID(for: entry)
        guard didBootstrapWorkspace, !CockpitSupersededGuard.shared.notified.contains(episode) else { return }
        let ports = QuotaWaitPorts.live()
        let parent = ports.links.links[session.id]?.parent
        // The episode counts as told only once an owner is there to hear it.
        guard let owner = workspaceSessions.first(where: { $0.id == parent })
            ?? runningProjectLead(of: session.projectID), owner.id != session.id else { return }
        CockpitSupersededGuard.shared.notified.insert(episode)
        let text = "[Cockpit] \(session.session) (Auftrag \(entry.delegationID)) wurde nicht wieder angestartet: "
            + "ersetzt durch \(entry.successor). Limit-Wiederanlauf, Kontowechsel, Goal-Resume und reopen setzen "
            + "einen ersetzten Auftrag nie fort; \(entry.successor) führt die Arbeit weiter. Nichts neu delegieren."
        let note = SessionNoteRequest(
            id: episode, senderID: session.id.rawValue.uuidString, targetID: owner.id.rawValue.uuidString,
            text: text, hints: .init(
                sessionID: session.id.rawValue.uuidString, processAncestors: [],
                accountID: session.accountID.rawValue.uuidString, workingDirectory: session.path,
            ),
        )
        Task { await Self.deliverQuotaWaitNote(note, ports: ports) }
    }

    private static func deliverQuotaWaitNote(_ note: SessionNoteRequest, ports: QuotaWaitPorts) async {
        let inbox = ports.inbox
        // A note already waiting or delivered is never written again: a rewrite with a new date would
        // fail its delivery's digest check and hold it (review of TC#29).
        let exists: Bool
        do {
            exists = try await CockpitStalledGoals.noteExists(note.id, inbox: inbox, journal: ports.journal)
        } catch {
            // An unreadable journal never swallows the episode's only note: the waiting notes decide alone.
            CockpitOrchestrationLog.logger.error(
                "quota wait note journal: \(error.localizedDescription, privacy: .public)",
            )
            let id = note.id
            exists = await Task.detached(priority: .utility) {
                inbox.pendingNotes().contains { $0.request.id == id }
            }.value
        }
        guard !exists else { return }
        await submitQuotaWaitNote(note, inbox: inbox, target: note.targetID)
    }

    static let quotaWaitCommentsKey = "quotaWaitTicketComments"

    /// True once per episode, across restarts: the episode is recorded before the comment goes out, so a
    /// second pass, a concurrent one or a crash after the post never comments again.
    static func claimQuotaWaitComment(_ episode: String, defaults: UserDefaults) -> Bool {
        var seen = defaults.stringArray(forKey: quotaWaitCommentsKey) ?? []
        guard !seen.contains(episode) else { return false }
        seen.append(episode)
        defaults.set(Array(seen.suffix(200)), forKey: quotaWaitCommentsKey)
        return true
    }

    /// The ticket the worker's delegation is bound to, as the board last read confirms it: the lead's binding
    /// book names it, else the board's own binding (a click start). The book keeps bound entries after the board
    /// moved on, and a board not read yet confirms nothing: no comment rather than one on a ticket that is not
    /// the worker's any more. A reservation not bound yet names no ticket either.
    @MainActor static func quotaWaitTicket(
        of delegationID: String, ports: QuotaWaitPorts,
    ) async -> BoardIssueReference? {
        await ports.bindings.load()
        let booked = ports.bindings.book.entries.last { $0.delegationID == delegationID && $0.boundAt != nil }
        let bound = ports.items.filter { $0.binding?.delegationID == delegationID }.map(\.reference)
        if let booked {
            return bound.first { BoardLeadReservations.same($0, booked.reference) }
        }
        return bound.first
    }

    /// One try: a failed comment is logged, not repeated, so a board hiccup never posts the episode twice.
    private nonisolated static func commentQuotaWait(
        _ text: String, on ticket: BoardIssueReference, board: any BoardPort,
    ) async {
        do {
            try await board.comment(on: ticket, text: text)
            CockpitOrchestrationLog.logger.notice("quota wait comment on \(ticket.text, privacy: .public)")
        } catch {
            CockpitOrchestrationLog.logger.error(
                "quota wait comment on \(ticket.text, privacy: .public) failed: \(error, privacy: .public)",
            )
        }
    }

    /// The ticket's waiting reason. Issues are seen by more than the owner: the account's name and the switch
    /// reason (subscription or credit state of named accounts) stay in the owner's note.
    nonisolated static let quotaWaitComment = "Wartet auf Kontingent: Das Konto der Session ist am Limit, und kein "
        + "anderes Konto oder Modell kann die Arbeit übernehmen. Die Session setzt selbst fort, sobald ein Konto "
        + "wieder Kontingent hat."

    /// The inbox write stays off the main thread (Scripts/check-ui-thread-io.sh).
    private nonisolated static func submitQuotaWaitNote(
        _ note: SessionNoteRequest, inbox: DelegationInbox, target: String,
    ) async {
        await Task.detached(priority: .utility) {
            do {
                try inbox.submit(note)
                CockpitOrchestrationLog.logger.notice(
                    "quota wait note \(note.id, privacy: .public) to owner \(target, privacy: .public)",
                )
            } catch {
                CockpitOrchestrationLog.logger.error(
                    "quota wait note failed: \(error.localizedDescription, privacy: .public)",
                )
            }
        }.value
    }

    /// One note per tile, account and hour; `noteExists` keeps a second episode in that hour from rewriting it.
    nonisolated static func quotaWaitNoteID(_ session: SessionID, account: AccountID, now: Date) -> String {
        let hour = Int(now.timeIntervalSince1970 / 3600)
        return "quota-wait-\(session.rawValue.uuidString.prefix(8))-\(account.rawValue.uuidString.prefix(8))-\(hour)"
            .lowercased()
    }

    nonisolated static func quotaWaitNote(
        session: String, account: String, reason: String, delegation: String?, files: [String],
    ) -> String {
        // Notes allow 1000 characters (`SessionNoteRules.maximumLength`): reason and files are capped.
        let reason = reason.count > 300 ? String(reason.prefix(299)) + "…" : reason
        let listed = files.prefix(5).map { $0.count > 60 ? "…" + $0.suffix(59) : $0 }
        let shown = listed.joined(separator: ", ") + (files.count > 5 ? ", …" : "")
        let claim = files.isEmpty ? "" : " Gehaltene Dateien: \(shown)."
        let task = delegation.map { " (Auftrag \($0))" } ?? ""
        let text = """
        [Cockpit] \(session)\(task) wartet auf Kontingent: \(account) ist am Limit, und kein anderes Konto \
        oder Modell kann die Arbeit übernehmen. \(reason)\(claim) Die Kachel setzt von selbst fort, sobald ein \
        Konto wieder Kontingent hat. Board-Wartegrund: „Wartet auf Kontingent“. Nicht neu delegieren.
        """
        let limit = SessionNoteRules.maximumLength
        return text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }

    /// "Wartet auf Kontingent bis <Reset>" for a limited session no account takes (TC#296), from the
    /// windows the account's own reading shows used up; nil while none is or no reset is known.
    func limitSwitchQuotaWait(_ accountID: AccountID, now: Date = Date()) -> String? {
        let windows: [(used: Double, resetsAt: Date?)]
        if ClaudeSessionSupport.isClaude(accountID) {
            let usage = CockpitUsageBridge.shared.claude[accountID.rawValue.uuidString]
            windows = [usage?.fiveHour, usage?.sevenDay].compactMap { $0.map { ($0.usedPercent, $0.resetsAt) } }
        } else {
            let usage = usageController.state(for: accountID)?.snapshot
            let plan = usage?.extraWindows.filter(\.countsAsPlanLimit).map(\.window) ?? []
            let all = [usage?.primary, usage?.secondary].compactMap(\.self) + plan
            windows = all.map { ($0.usedPercent, $0.resetsAt) }
        }
        guard let reset = CockpitLimitSwitch.quotaReset(windows, now: now) else { return nil }
        let shown = reset.formatted(date: .abbreviated, time: .shortened)
        return String(localized: "Wartet auf Kontingent bis \(shown).", bundle: .main)
    }

    /// The gap reason with "Wartet auf Kontingent bis <Reset>" when the account's reading names it.
    func limitSwitchWithQuotaWait(_ accountID: AccountID, _ reason: String) -> String {
        [reason, limitSwitchQuotaWait(accountID)].compactMap(\.self).joined(separator: " ")
    }
}
