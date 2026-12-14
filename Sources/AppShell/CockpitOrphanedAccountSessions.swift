import AutomationDomain
import CoreDomain
import Foundation

/// Sessions bound to an account that no list owns anymore: the user removed it, or a removed
/// installation left its binding behind. Nothing starts them there; the inbox names them once per
/// account with the way out (TC#102). A switch to an available account clears the entry.
enum CockpitOrphanedAccountSessions {
    struct Entry: Equatable {
        let session: WorkspaceSession
        let isLead: Bool
    }

    static let eventPrefix = "orphaned-account|"
    static let listedNames = 12

    /// The orphaned sessions by account, leads first, then by name.
    static func group(
        _ sessions: [WorkspaceSession], isKnown: (AccountID) -> Bool, isLead: (SessionID) -> Bool,
    ) -> [AccountID: [Entry]] {
        var groups: [AccountID: [Entry]] = [:]
        for session in sessions where !isKnown(session.accountID) {
            groups[session.accountID, default: []].append(.init(session: session, isLead: isLead(session.id)))
        }
        return groups.mapValues { entries in
            entries.sorted {
                $0.isLead != $1.isLead ? $0.isLead : label($0.session) < label($1.session)
            }
        }
    }

    /// One informational entry per account; `entries` empty resolves an earlier one.
    static func event(account: AccountID, entries: [Entry], now: Date = Date()) -> InboxEvent {
        let short = String(account.rawValue.uuidString.prefix(8))
        guard !entries.isEmpty else {
            return InboxEvent(
                id: eventPrefix + account.rawValue.uuidString, kind: .recovery, status: .resolved,
                title: String(localized: "Konto \(short): keine Sessions mehr gebunden", bundle: .main),
                body: String(localized: "Alle Sessions dieses entfernten Kontos sind umgestellt.", bundle: .main),
                source: .init(label: short, accountID: account), createdAt: now,
            )
        }
        let leads = entries.filter(\.isLead).count
        let lines = entries.prefix(listedNames).map { entry in
            "• " + label(entry.session) + (entry.isLead ? " (Projekt-Lead)" : "")
        }
        let more = entries.count > listedNames
            ? [String(localized: "… und \(entries.count - listedNames) weitere", bundle: .main)] : []
        let hint = String(
            localized: """
            Das Konto steht in keiner Kontenliste mehr; diese Sessions starten dort nicht. Über „Sessions zentral \
            steuern“ oder cockpit_runtime_switch auf ein verfügbares Konto umstellen. Verlauf und Ordner bleiben.
            """,
            bundle: .main,
        )
        return InboxEvent(
            id: eventPrefix + account.rawValue.uuidString, kind: .recovery, status: .informational,
            title: String(
                localized: "Konto \(short) entfernt: \(entries.count) Sessions gebunden, davon \(leads) Leads",
                bundle: .main,
            ),
            body: ([hint, ""] + lines + more).joined(separator: "\n"),
            source: .init(label: short, accountID: account), createdAt: now,
        )
    }

    static func label(_ session: WorkspaceSession) -> String {
        "\(session.project) · \(session.session)"
    }
}

extension CockpitRootView {
    /// Whether any account list owns `id`. Before the Codex list has loaded nothing counts as orphaned.
    func ownsAccount(_ id: AccountID) -> Bool {
        id == ClaudeSessionSupport.accountID
            || accountController.accounts.contains { $0.id == id }
            || ClaudeAccountsController.shared.account(id) != nil
            || OpenCodeSessionSupport.isOpenCodeAccount(id)
    }

    /// Reports the inventory once per change of an account's orphaned sessions (one inbox entry per
    /// account, updated in place) and resolves an entry whose sessions were all switched away.
    func reportOrphanedAccountSessions(_ automation: CockpitAutomationCoordinator) async {
        guard !accountController.accounts.isEmpty else { return }
        await ClaudeRetiredAccounts.load()
        seedOrphanedAccountMemory(automation)
        let groups = CockpitOrphanedAccountSessions.group(
            allWorkspaceSessions, isKnown: ownsAccount, isLead: isProjectLeadTile,
        )
        let reported = CockpitOrphanedAccountMemory.reported
        let signature = groups.mapValues { $0.map(\.session.id) }
        guard signature != reported else { return }
        let resolved = Set(reported.keys).subtracting(groups.keys)
        do {
            for (account, entries) in groups where reported[account] != signature[account] {
                try await automation.inboxProjection.upsertIfChanged(
                    CockpitOrphanedAccountSessions.event(account: account, entries: entries),
                )
            }
            for account in resolved {
                try await automation.inboxProjection.upsertIfChanged(
                    CockpitOrphanedAccountSessions.event(account: account, entries: []),
                )
            }
            CockpitOrphanedAccountMemory.reported = signature
        } catch {
            CockpitOrchestrationLog.logger.error("orphaned account report failed: \(error.localizedDescription)")
        }
    }
}

extension CockpitRootView {
    /// After a restart the memory is empty: an open entry from the last run counts as reported with
    /// no sessions, so it is updated, or resolved once its account has none left.
    func seedOrphanedAccountMemory(_ automation: CockpitAutomationCoordinator) {
        // Only a refreshed mirror shows the last run's entries; a failed refresh seeds on a later pass.
        guard !CockpitOrphanedAccountMemory.seeded, automation.inboxProjection.error == nil else { return }
        CockpitOrphanedAccountMemory.seeded = true
        let prefix = CockpitOrphanedAccountSessions.eventPrefix
        for item in automation.inboxProjection.mirroredItems
            where item.id.hasPrefix(prefix) && item.event.status != .resolved {
            guard let id = UUID(uuidString: String(item.id.dropFirst(prefix.count))) else { continue }
            CockpitOrphanedAccountMemory.reported[AccountID(rawValue: id)] = []
        }
    }
}

@MainActor
enum CockpitOrphanedAccountMemory {
    /// The session IDs last reported per account in this run.
    static var reported: [AccountID: [SessionID]] = [:]
    static var seeded = false
}
