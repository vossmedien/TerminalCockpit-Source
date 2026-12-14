import AccountRuntimeAdapter
import Foundation

/// The budget sources' key presence, read off the main thread (see `ProviderKeyPresenceCache`).
@MainActor
enum AppProviderKeyPresence {
    nonisolated static let soniox = ProviderBudgetKeychain(
        service: "de.exampleorg.TerminalCockpit.voice.soniox",
        dataProtection: false,
    )

    static let cache = ProviderKeyPresenceCache {
        ProviderKeyPresenceCache.Presence(
            elevenLabs: ProviderBudgetKeychain.elevenLabs.hasKey,
            openAIAdmin: ProviderBudgetKeychain.openAIAdmin.hasKey,
            soniox: soniox.hasKey,
        )
    }

    /// Saving or removing a key reads the presence again before the confirmation returns, so the
    /// reload that follows the confirmation shows the change.
    static func refreshing(
        _ change: @escaping @MainActor () async throws -> Bool,
    ) -> @MainActor () async throws -> Bool {
        {
            let confirmed = try await change()
            await cache.refresh()
            return confirmed
        }
    }
}
