import ClaudeCLIAdapter
import Foundation
import UsageFeature

extension CockpitUsageBridge {
    /// One inventory drives sidebar, menu bar and details, including unavailable accounts.
    var allRows: [UsageAccountRow] {
        let accounts = ClaudeAccountsController.shared
        let claudeRows = accounts.accounts.map { account in
            Self.claudeRow(
                account, usage: claude[account.id.rawValue.uuidString], observedAt: observedAt,
                apiCost: claudeAPICosts[account.id.rawValue],
            )
        }
        return claudeRows + (controller?.rows ?? [])
    }

    static func claudeRow(
        _ account: ClaudeAccount, usage: ClaudeUsageSnapshot?, observedAt: Date,
        apiCost: ClaudeAPICostSnapshot? = nil,
    ) -> UsageAccountRow {
        let usageAccount = UsageAccount(id: account.id, alias: account.alias)
        if account.isAPI {
            // API billing is separate from Claude Code's subscription quota; no balance is inferred.
            let snapshot = AccountUsageSnapshot(
                account: usageAccount, limitName: "Claude API", plan: nil, primary: nil, secondary: nil,
                source: "Claude API · Guthabenstand in der Claude Console\n" + apiCostNote(apiCost, account: account),
                fetchedAt: observedAt,
                staleAt: observedAt.addingTimeInterval(24 * 60 * 60), creditBalance: .unqueryable,
            )
            return UsageAccountRow(account: usageAccount, state: .fresh(snapshot))
        }
        guard let usage else {
            return UsageAccountRow(account: usageAccount, state: .unavailable(
                message: "Claude hat noch keine Kontingentdaten gemeldet. Anmeldung prüfen und aktualisieren.",
            ))
        }
        let snapshot = Self.snapshot(usage, account: usageAccount)
        return UsageAccountRow(
            account: usageAccount,
            state: snapshot.isFresh(at: observedAt) ? .fresh(snapshot) : .stale(snapshot),
        )
    }

    private static func apiCostNote(_ cost: ClaudeAPICostSnapshot?, account: ClaudeAccount) -> String {
        let label = "Beobachtete Sitzungskosten, geschätzt: "
        guard let cost, cost.accountID == account.id.rawValue else { return label + "nicht gemeldet" }
        let amount = cost.totalUSD.formatted(.currency(code: "USD").precision(.fractionLength(4)))
        return label + amount + " · zuletzt gemeldete Konversation " + String(cost.sessionID.uuidString.prefix(8))
            + " · Stand " + cost.capturedAt.formatted(date: .abbreviated, time: .shortened)
            + " · inklusive übernommener Vorgeschichte; kein Account-Gesamtverbrauch"
    }

    private static func snapshot(_ usage: ClaudeUsageSnapshot, account: UsageAccount) -> AccountUsageSnapshot {
        func window(_ value: ClaudeUsageSnapshot.Window?, minutes: Int) -> UsageWindow? {
            value.map { UsageWindow(usedPercent: $0.usedPercent, durationMinutes: minutes, resetsAt: $0.resetsAt) }
        }
        return AccountUsageSnapshot(
            account: account, limitName: "Claude Code", plan: nil,
            primary: window(usage.fiveHour, minutes: 300), secondary: window(usage.sevenDay, minutes: 10080),
            source: "Claude Code · /usage und Statuszeile", fetchedAt: usage.capturedAt,
            staleAt: usage.capturedAt.addingTimeInterval(300),
            extraWindows: usage.modelWeeks.sorted { $0.key < $1.key }.compactMap { name, week in
                window(week, minutes: 10080).map {
                    LabeledUsageWindow(label: String(localized: "Woche · \(name)", bundle: .main), window: $0)
                }
            },
        )
    }
}
