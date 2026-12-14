import CodexAPI
import CoreDomain
import Foundation
import UsageFeature

/// API providers beside the subscriptions: ElevenLabs reads its character allowance, the OpenAI
/// organization its month's spend through an admin key, or a manually confirmed console balance.
/// Soniox offers no balance and shows as not queryable. Native Codex credits remain separate.
/// Every configured OpenCode account is its own source with its own alias and home.
public enum ProviderBudgetSources {
    /// The balance the user read in the OpenAI console (USD); the settings store when, beside it.
    public static let openAIBudgetDefaultsKey = OpenAIAPIBalanceConfirmation.amountKey

    public static func sources(
        elevenLabs: Bool,
        openAIAdmin: Bool,
        soniox: Bool,
        openCode: Bool = false,
        openCodeHome: URL? = nil,
        openCodeAccountID: UUID? = nil,
        openCodeAccounts: [(id: UUID, alias: String, home: URL)] = [],
        antigravityAccounts: [(id: UUID, alias: String, home: URL?)] = [],
        openAIEntry: OpenAIAPIManualBalance? = OpenAIAPIBalanceConfirmation.read(),
    ) -> [UsageSource] {
        var result: [UsageSource] = []
        if elevenLabs {
            result.append(source("6E1A3C5B-0B7E-4F43-9D1E-3F0C8B5E1A01", "ElevenLabs", ElevenLabsUsageReader()))
        }
        if soniox {
            result.append(source("6E1A3C5B-0B7E-4F43-9D1E-3F0C8B5E1A02", "Soniox", UnqueryableUsageReader(
                name: "Soniox", note: "Soniox · kein Guthaben-Endpunkt, Stand in der Konsole",
            )))
        }
        for account in openCodeAccounts {
            result.append(UsageSource(
                account: UsageAccount(id: AccountID(rawValue: account.id), alias: account.alias),
                reader: OpenCodeUsageReader(home: account.home),
            ))
        }
        for account in antigravityAccounts {
            result.append(UsageSource(
                account: UsageAccount(id: AccountID(rawValue: account.id), alias: account.alias),
                reader: AntigravityUsageReader(isolatedHome: account.home),
            ))
        }
        if openCodeAccounts.isEmpty, openCode, let openCodeHome {
            let id = openCodeAccountID ?? UUID(uuid: (
                0x6E, 0x1A, 0x3C, 0x5B, 0x0B, 0x7E, 0x4F, 0x43,
                0x9D, 0x1E, 0x3F, 0x0C, 0x8B, 0x5E, 0x1A, 0x03,
            ))
            result.append(UsageSource(
                account: UsageAccount(id: AccountID(rawValue: id), alias: "OpenCode"),
                reader: OpenCodeUsageReader(home: openCodeHome),
            ))
        }
        // The existing single API budget identity. A manual confirmation does not need an admin key.
        if openAIAdmin || openAIEntry?.accountID == OpenAIAPIBalanceConfirmation.accountID {
            result.append(UsageSource(
                account: UsageAccount(id: OpenAIAPIBalanceConfirmation.accountID, alias: "OpenAI API"),
                reader: OpenAICostsUsageReader(hasAdminKey: openAIAdmin, entry: { openAIEntry }),
            ))
        }
        return result
    }

    private static func source(_ id: String, _ alias: String, _ reader: any CodexUsageReading) -> UsageSource {
        UsageSource(
            account: UsageAccount(id: AccountID(rawValue: UUID(uuidString: id) ?? UUID()), alias: alias),
            reader: reader,
        )
    }
}

/// Five minutes between reads, like OpenRouter: the monitor wakes every minute and must not send
/// a key-bearing request each time.
struct ElevenLabsUsageReader: CodexUsageReading {
    var client = ElevenLabsBudgetClient()

    func readUsage() async throws -> CodexUsageSnapshot {
        let budget: ElevenLabsBudget
        do {
            budget = try await client.read()
        } catch ProviderBudgetError.credential {
            throw CodexUsageReadError.authenticationRequired(
                message: "ElevenLabs hat den API-Schlüssel abgelehnt. Bitte in der Accountverwaltung prüfen.",
            )
        }
        return Self.snapshot(budget, now: Date())
    }

    static func snapshot(_ budget: ElevenLabsBudget, now: Date) -> CodexUsageSnapshot {
        CodexUsageSnapshot(
            limitName: "ElevenLabs", plan: nil,
            primary: CodexUsageWindow(
                usedPercent: budget.usedPercent,
                windowDurationMinutes: nil,
                resetsAt: budget.resetsAt,
            ),
            secondary: nil, source: "ElevenLabs · Zeichen im Abrechnungszeitraum · /v1/user/subscription",
            fetchedAt: now, staleAt: now.addingTimeInterval(300), creditBalance: nil,
        )
    }

    func waitForUsageUpdate(timeout: Duration) async -> Bool {
        try? await Task.sleep(for: timeout)
        return false
    }
}

/// An explicitly confirmed console stand, optionally accompanied by organization month costs.
/// Costs are separate metadata and never subtracted to invent a live provider balance.
struct OpenAICostsUsageReader: CodexUsageReading {
    var client = OpenAICostsClient()
    var hasAdminKey = true
    var entry: @Sendable () -> OpenAIAPIManualBalance? = { OpenAIAPIBalanceConfirmation.read() }

    func readUsage() async throws -> CodexUsageSnapshot {
        if let entry = entry() {
            guard entry.accountID == OpenAIAPIBalanceConfirmation.accountID else {
                throw OpenAIAPIManualBalanceError.wrongAccount
            }
            // A cost-source outage must not erase a user's confirmed historical stand.
            let month: Decimal? = if hasAdminKey {
                try? await client.monthSpend()
            } else {
                nil
            }
            return Self.snapshot(month: month, entry: entry, now: Date(), costsConfigured: hasAdminKey)
        }
        do {
            guard hasAdminKey else { throw ProviderBudgetError.credential("OpenAI") }
            let month = try await client.monthSpend()
            return Self.snapshot(month: month, entry: nil, now: Date())
        } catch ProviderBudgetError.credential {
            throw CodexUsageReadError.authenticationRequired(
                message: "OpenAI-Admin-Schlüssel fehlt, ist nicht freigegeben oder abgelehnt. "
                    + "Bitte in der Accountverwaltung eintragen.",
            )
        }
    }

    static func snapshot(
        month: Decimal?, entry: OpenAIAPIManualBalance?, now: Date, costsConfigured: Bool = true,
    ) -> CodexUsageSnapshot {
        let balance: AccountCreditBalance
        let source: String
        let monthText = month.map { "Organisationsverbrauch diesen Monat \(format($0)) $" }
            ??
            (costsConfigured ? "Organisationskosten derzeit nicht verfügbar" :
                "Kein Admin-Key für Organisationskosten")
        if let entry {
            balance = .init(
                isAvailable: true, amounts: [.init(currency: "USD", total: entry.amountUSD, granted: 0, toppedUp: 0)],
                hasFundingBreakdown: false, provenance: .manuallyConfirmed(at: entry.confirmedAt),
            )
            let confirmed = entry.confirmedAt.formatted(date: .numeric, time: .shortened)
            source = "OpenAI API · Konsolenstand manuell bestätigt am \(confirmed) · kein automatischer "
                + "Guthabenabgleich · \(monthText) (separat; kein Abzug vom bestätigten Stand)"
        } else {
            balance = .init(
                isAvailable: true,
                amounts: month.map { [.init(currency: "USD", total: $0, granted: 0, toppedUp: 0)] } ?? [],
                hasFundingBreakdown: false, isSpend: true,
            )
            source = "OpenAI API · \(monthText) · Guthabenstand aus der OpenAI-Konsole im Accountdialog bestätigen"
        }
        return CodexUsageSnapshot(
            limitName: "OpenAI API", plan: nil, primary: nil, secondary: nil, source: source,
            fetchedAt: now, staleAt: now.addingTimeInterval(300), creditBalance: balance,
        )
    }

    private static func format(_ value: Decimal) -> String {
        value.formatted(.number.precision(.fractionLength(2)))
    }

    func waitForUsageUpdate(timeout: Duration) async -> Bool {
        try? await Task.sleep(for: timeout)
        return false
    }
}

/// A provider in use without a balance endpoint: said once, never polled.
struct UnqueryableUsageReader: CodexUsageReading {
    let name: String
    let note: String

    func readUsage() async throws -> CodexUsageSnapshot {
        let now = Date()
        return CodexUsageSnapshot(
            limitName: name, plan: nil, primary: nil, secondary: nil, source: note, fetchedAt: now,
            staleAt: now.addingTimeInterval(24 * 60 * 60), creditBalance: .unqueryable,
        )
    }

    func waitForUsageUpdate(timeout: Duration) async -> Bool {
        try? await Task.sleep(for: timeout)
        return false
    }
}
