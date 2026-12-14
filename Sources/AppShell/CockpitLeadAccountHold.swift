import CoreDomain
import Foundation

/// Why a lead stays closed although input waits for it. Automatic work never runs on an account billed
/// per use, and a reserve holds an exhausted one (user decision 1.11.2026, ADR 0055 point 21).
enum CockpitLeadAccountHold: String {
    case perUse
    case reserve
    /// Right after launch, before the first usage reading: passes by itself and is never announced (AC-S1).
    case unverified
}

/// Leads held by their account, and running ones their provider refuses for lack of credit. Neither
/// changes by trying again, nor does the Cockpit move them: the user hears of it once per episode, in
/// one line, also of inputs older than the watchdog's horizon. Those are the ones that waited unseen.
@MainActor
enum CockpitLeadAccountNotice {
    static let announcedKey = "cockpit.lead-account-notice.announced"
    /// Separate from the leads' marks: those end with the episode, a message is told once.
    static let heldInputsKey = "cockpit.lead-account-notice.held-inputs"
    /// Leads whose worker reports stay in the inbox: the journal takes none for a closed lead.
    static var heldReports = Set<SessionID>()

    static func mark(_ hold: CockpitLeadAccountHold, lead: SessionID) -> String {
        hold.rawValue + ":" + lead.rawValue.uuidString
    }

    static func creditMark(_ lead: SessionID) -> String {
        "credit:" + lead.rawValue.uuidString
    }

    /// The start of the user's own message, so a line says which one it means.
    static func excerpt(_ text: String, limit: Int = 60) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }

    /// The message, the reason it waits and what the user can do about it.
    static func heldInputLine(_ hold: CockpitLeadAccountHold, lead: String, text: String) -> String {
        let message = excerpt(text)
        switch hold {
        case .perUse:
            return String(
                localized: """
                Deine Nachricht an \(lead) wartet: „\(message)“. Das Konto des Leads rechnet pro Nutzung ab, dort \
                startet das Cockpit keinen Lead von selbst. Lege ihn auf ein Abo-Konto, dann kommt sie an.
                """,
                bundle: .main,
            )
        case .unverified:
            return String(
                // swiftlint:disable:next line_length
                localized: "Deine Nachricht an \(lead) wartet: „\(message)“. Der Kontostand wird nach dem Start gelesen.",
                bundle: .main,
            )
        case .reserve:
            return String(
                localized: """
                Deine Nachricht an \(lead) wartet: „\(message)“. Das Konto des Leads liegt an der Reserve. Sie \
                kommt an, sobald es wieder Kontingent hat; sofort, wenn du ihn auf ein anderes Konto legst.
                """,
                bundle: .main,
            )
        }
    }

    static func userLine(perUse: [String], reserve: [String], refused: [String]) -> String {
        var parts: [String] = []
        if !perUse.isEmpty {
            let names = perUse.sorted().joined(separator: ", ")
            parts.append(String(
                localized: """
                Reports warten auf diese Leads: \(names). Ihr Konto rechnet pro Nutzung ab, dort startet \
                das Cockpit keinen Lead von selbst. Lege sie auf ein Abo-Konto, dann kommen die Reports an.
                """,
                bundle: .main,
            ))
        }
        if !reserve.isEmpty {
            let names = reserve.sorted().joined(separator: ", ")
            parts.append(String(
                localized: """
                Reports warten auf diese Leads: \(names). Ihr Konto liegt an der Reserve, sie starten von \
                selbst, sobald es wieder Kontingent hat.
                """,
                bundle: .main,
            ))
        }
        if !refused.isEmpty {
            let names = refused.sorted().joined(separator: ", ")
            parts.append(String(
                localized: """
                Diese Leads laufen, bekommen vom Anbieter aber keine Antwort, ihr Konto hat kein Guthaben: \
                \(names). Lege sie auf ein Abo-Konto, dann arbeiten sie weiter.
                """,
                bundle: .main,
            ))
        }
        return parts.joined(separator: " ")
    }
}

extension CockpitRootView {
    /// What keeps automatic work off this account. A person can still start a lead there.
    func accountHold(_ account: AccountID) -> CockpitLeadAccountHold? {
        let reserve = CockpitAccountWorkReserve.shared
        return Self.accountHold(
            perUse: accountBillsPerUse(account), usageSettled: reserve.usageSettled,
            atReserve: reserve.blocked[account] != nil,
        )
    }

    /// The one order: billing per use, then a launch without its first usage reading, then the reserve.
    nonisolated static func accountHold(perUse: Bool, usageSettled: Bool, atReserve: Bool) -> CockpitLeadAccountHold? {
        if perUse {
            return .perUse
        }
        guard usageSettled else { return .unverified }
        return atReserve ? .reserve : nil
    }

    /// Nil for a lead that runs or starts: its process needs no wake.
    func leadAccountHold(_ session: WorkspaceSession) -> CockpitLeadAccountHold? {
        let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
        guard lifecycle?.isRunning != true, lifecycle?.state != .starting else { return nil }
        return accountHold(session.accountID)
    }

    /// A subscription account resuming the conversation still reads the old refusal until Claude answers.
    func leadCreditRefused(_ session: WorkspaceSession) -> Bool {
        accountBillsPerUse(session.accountID) && ClaudeActivityMonitor.shared.creditRefused.contains(session.id)
    }

    /// An account billed per use has no quota to read. Its last real refusal is the only sign of an empty
    /// balance, kept per account across rollback and restart (`CockpitAccountCreditRefusals`); without it a
    /// group would pass its next limit switch to it again. The one rule for selection, preflight, the
    /// group's still-wanted check and the worker router (`releasesAccountIntent`, TC#70).
    /// A subscription Claude Code may not use (payment past due) counts the same (TC#165).
    func accountOutOfCredit(_ account: AccountID) -> String? {
        accountHasCreditBalance(account) && CockpitAccountCreditRefusals.refusedAt(account) != nil
            ? String(localized: "Kein Guthaben auf dem Konto.", bundle: .main) : accountSubscriptionRefusal(account)
    }

    /// The same refusal with the account's name, as a switch failure or gap names it.
    func accountCreditRefusal(_ account: AccountID) -> String? {
        accountOutOfCredit(account).map { "\(switchAccountAlias(account)): \($0)" }
    }

    func switchAccountAlias(_ account: AccountID) -> String {
        ClaudeAccountsController.shared.account(account)?.alias
            ?? accountController.accounts.first { $0.id == account }?.alias
            ?? OpenCodeAccountsController.shared.account(account)?.alias
            ?? String(account.rawValue.uuidString.prefix(8))
    }

    func leadIsHeld(_ id: SessionID) -> Bool {
        isProjectLeadTile(id) && workspaceSessions.first { $0.id == id }.flatMap(leadAccountHold) != nil
    }

    /// One line per message, across restarts and for as long as it waits, however often its lead
    /// is held. Nothing to tell prunes nothing: an empty journal after a start must not forget them.
    private func announceHeldUserInputs(_ inputs: [NativeInstructionRecord], leads: Set<SessionID>) {
        guard !inputs.isEmpty else { return }
        var lines: [String: String] = [:]
        for record in inputs where leads.contains(record.receipt.target.sessionID) {
            guard let lead = workspaceSessions.first(where: { $0.id == record.receipt.target.sessionID }),
                  let hold = leadAccountHold(lead), hold != .unverified,
                  record.receipt.projectLead.flatMap(assignedLeadTile(replacing:)) == nil else { continue }
            lines[record.receipt.intentID] = CockpitLeadAccountNotice.heldInputLine(
                hold, lead: SessionDisplayName.label(for: lead, among: workspaceSessions), text: record.text,
            )
        }
        let fresh = CockpitLeadDeliveryWatchdog.claimFresh(
            Set(lines.keys), open: Set(inputs.map(\.receipt.intentID)), key: CockpitLeadAccountNotice.heldInputsKey,
        )
        guard !fresh.isEmpty else { return }
        let told = fresh.sorted().compactMap { lines[$0] }
        Task {
            for line in told {
                await orchestration?.noteForUser(line)
            }
        }
    }

    func announceLeadAccountHolds(leads: Set<SessionID>, records: [NativeInstructionRecord]) {
        // Before the first read nobody counts as refused, and that would end every known episode.
        guard ClaudeActivityMonitor.shared.hasRead else { return }
        CockpitLeadAccountNotice.heldReports = CockpitLeadAccountNotice.heldReports.filter(leadIsHeld)
        let open = records.filter { $0.receipt.phase == .waiting && $0.receipt.launchPlan == nil }
        let inputs = open.filter(CockpitLeadDeliveryWatchdog.isFromUser)
        // A user's own message gets its own line; the lead's line speaks of reports.
        let waiting = Set(open.filter { !CockpitLeadDeliveryWatchdog.isFromUser($0) }
            .map(\.receipt.target.sessionID)).union(CockpitLeadAccountNotice.heldReports)
        announceHeldUserInputs(inputs.filter(Self.isUserWords), leads: leads)
        var perUse: [String] = [], reserve: [String] = [], refused: [String] = []
        var marks = Set<String>()
        for session in workspaceSessions where leads.contains(session.id) {
            let label = SessionDisplayName.label(for: session, among: workspaceSessions)
            if leadCreditRefused(session) {
                refused.append(label)
                marks.insert(CockpitLeadAccountNotice.creditMark(session.id))
            }
            guard waiting.contains(session.id), let hold = leadAccountHold(session), hold != .unverified
            else { continue }
            marks.insert(CockpitLeadAccountNotice.mark(hold, lead: session.id))
            if hold == .perUse {
                perUse.append(label)
            } else {
                reserve.append(label)
            }
        }
        guard CockpitLeadDeliveryWatchdog.claimAnnouncement(
            marks, open: marks, key: CockpitLeadAccountNotice.announcedKey,
        ) else { return }
        let held = marks.sorted().joined(separator: " ")
        CockpitOrchestrationLog.logger.notice("lead account holds: \(held, privacy: .public)")
        let line = CockpitLeadAccountNotice.userLine(perUse: perUse, reserve: reserve, refused: refused)
        Task { await orchestration?.noteForUser(line) }
    }
}
