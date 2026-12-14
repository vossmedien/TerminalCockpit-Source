import CoreDomain
import Foundation
import OSLog

/// Until 1595 the app showed "Claude (lokal)" (`~/.claude`) without the user adding it and used it as a
/// silent fallback. Since then Claude accounts exist only when added, like OpenAI accounts. An earlier
/// installation keeps that entry once as if the user had added it, so its sessions, switch groups and
/// bindings stay intact; the marker records when and whether it was kept. No credentials are copied.
extension ClaudeAccountsController {
    static let explicitAccountsMarkerKey = "cockpit.claude.accounts.explicit-since"
    private static let log = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "accounts")

    static var localAccount: ClaudeAccount {
        ClaudeAccount(
            id: ClaudeSessionSupport.accountID,
            alias: String(localized: "Claude (lokal)", bundle: .main), isolated: false,
        )
    }

    static func migrateImplicitLocal(_ stored: [ClaudeAccount], defaults: UserDefaults) -> [ClaudeAccount] {
        guard defaults.string(forKey: explicitAccountsMarkerKey) == nil else { return stored }
        let local = localAccount
        let earlierInstallation = defaults.dictionaryRepresentation().keys.contains {
            $0.hasPrefix("cockpit.") && $0 != explicitAccountsMarkerKey
        }
        let keepsLocal = earlierInstallation && !stored.contains { $0.id == local.id }
        let accounts = keepsLocal ? [local] + stored : stored
        if keepsLocal, let data = try? JSONEncoder().encode(accounts) {
            defaults.set(data, forKey: storageKey)
        }
        // The Claude coordinator ran on the local login so far; that choice becomes explicit once.
        if earlierInstallation, accounts.contains(where: { $0.id == local.id }),
           defaults.string(forKey: ClaudeCoordinatorAccount.storageKey) == nil {
            defaults.set(local.id.rawValue.uuidString, forKey: ClaudeCoordinatorAccount.storageKey)
        }
        let kept = accounts.contains { $0.id == local.id }
        defaults.set(
            ISO8601DateFormatter().string(from: Date()) + (kept ? " local-kept" : " no-local"),
            forKey: explicitAccountsMarkerKey,
        )
        log.notice("claude accounts explicit since now; local entry kept \(kept, privacy: .public)")
        return accounts
    }
}
