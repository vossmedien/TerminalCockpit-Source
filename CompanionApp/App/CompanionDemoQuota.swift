#if DEBUG
    import CompanionAPI
    import Foundation

    extension CompanionDemoTransport {
        /// Neutral accounts for the quota row and sheet (TC#131): free, tight, at the limit and billed by use.
        static func quotaFixture(now: Date) -> CompanionQuotaDigest {
            func window(_ label: String, _ remaining: Double, hours: Double?) -> CompanionQuotaDigest.Window {
                .init(label: label, remaining: remaining, resetsAt: hours.map { now.addingTimeInterval($0 * 3600) })
            }
            func account(
                _ index: Int, _ alias: String, _ provider: String, inUse: Bool = false,
                _ windows: [CompanionQuotaDigest.Window],
            ) -> CompanionQuotaDigest.Account {
                .init(
                    id: demoID(UInt8(0xA0 + index)).uuidString.lowercased(), alias: alias, provider: provider,
                    inUse: inUse,
                    windows: windows,
                )
            }
            return CompanionQuotaDigest(observedAt: now.addingTimeInterval(
                ProcessInfo.processInfo.arguments.contains("--demo-mac-offline") ? -25 * 60 : -40,
            ), accounts: [
                account(1, "Claude Erst", "claude", [
                    window("5 Std.", 0.62, hours: 2),
                    window("Woche", 0, hours: 74),
                    window("Woche · Fable", 0.4, hours: 74),
                ]),
                account(2, "Claude Zweit", "claude", inUse: true, [
                    window("5 Std.", 0.88, hours: 4.2), window("Woche", 0.13, hours: 145),
                ]),
                account(3, "Codex Team", "codex", [window("5 Std.", 1, hours: nil), window("Woche", 0, hours: 98)]),
                account(4, "Codex Zweit", "codex", inUse: true, [
                    window("5 Std.", 0.71, hours: 1), window("Woche", 0.46, hours: 50),
                ]),
                account(5, "Opencode Eins", "opencode", [window("Monat", 0.35, hours: 400)]),
                account(6, "API-Konto", "deepseek", []),
            ])
        }
    }
#endif
