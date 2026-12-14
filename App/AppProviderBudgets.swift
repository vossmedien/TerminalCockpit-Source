import AccountRuntimeAdapter
import AppShell
import CoreDomain
import Foundation
import JevDecisionAdapter
import UsageFeature
import VoiceConversationAdapter
import VoiceInputSpeechAdapter

/// Central account-dialog composition. Existing credential services and the sole OpenAI API
/// budget identity are preserved; no credentials are migrated or copied to Codex profiles.
@MainActor
enum AppProviderBudgets {
    /// Usage reloads call this on the main actor; it reads only the cached key presence.
    static var sources: [UsageSource] {
        let presence = AppProviderKeyPresence.cache.current()
        return ProviderBudgetSources.sources(
            elevenLabs: presence.elevenLabs, openAIAdmin: presence.openAIAdmin, soniox: presence.soniox,
            openCodeAccounts: OpenCodeUsageAccounts.entries(),
            antigravityAccounts: AntigravityUsageAccounts.entries(),
        )
    }

    static func installKeyEntries() {
        Task { await AppProviderKeyPresence.cache.refresh() }
        CockpitUsageSources.provider = { [AppDecisionServices.usageSource] + sources }
        installBudgetAccounts()
        CockpitProviderKeys.entries = [elevenLabsEntry] + openAIEntries + [sonioxEntry, openRouterEntry]
    }

    private static var elevenLabsEntry: ProviderKeyEntry {
        let store = ProviderBudgetKeychain.elevenLabs
        return ProviderKeyEntry(
            id: "elevenlabs", providerID: "elevenlabs", providerTitle: "ElevenLabs",
            title: String(localized: "ElevenLabs-API-Schlüssel", bundle: .main), placeholder: "sk_…",
            usageAccountID: accountID("6E1A3C5B-0B7E-4F43-9D1E-3F0C8B5E1A01"),
            isConfigured: { try await Task.detached { try store.isConfigured() }.value },
            saveConfirmed: { value in
                let confirmed = try await Task.detached { try store.save(value); return true }.value
                await AppProviderKeyPresence.cache.refresh()
                return confirmed
            },
            removeConfirmed: AppProviderKeyPresence.refreshing {
                try await Task.detached { try store.removeExplicitly(); return true }.value
            },
            onlineCheck: .usage,
        )
    }

    private static var openAIEntries: [ProviderKeyEntry] {
        let store = ProviderBudgetKeychain.openAIAdmin
        return [
            ProviderKeyEntry(
                id: "openai-voice", providerID: "openai", providerTitle: "OpenAI API",
                title: String(localized: "API-Schlüssel für Sprachgespräche", bundle: .main), placeholder: "sk-…",
                usageAccountID: OpenAIAPIBalanceConfirmation.accountID,
                isConfigured: { try await OpenAILiveCredential.isConfigured() },
                saveConfirmed: { try await OpenAILiveCredential.save($0) },
                removeConfirmed: { try await OpenAILiveCredential.remove() },
                isExternallyManaged: { ProcessInfo.processInfo.environment["OPENAI_API_KEY"]?.isEmpty == false },
                onlineCheck: .httpStatus { try await OpenAILiveModelCatalog.onlineStatus() },
            ),
            ProviderKeyEntry(
                id: "openai-admin", providerID: "openai", providerTitle: "OpenAI API",
                title: String(localized: "Optionaler Admin-Schlüssel für Organisationskosten", bundle: .main),
                placeholder: "sk-admin-…", usageAccountID: OpenAIAPIBalanceConfirmation.accountID,
                isConfigured: { try await Task.detached { try store.isConfigured() }.value },
                saveConfirmed: { value in
                    let confirmed = try await Task.detached { try store.save(value); return true }.value
                    await AppProviderKeyPresence.cache.refresh()
                    return confirmed
                },
                removeConfirmed: AppProviderKeyPresence.refreshing {
                    try await Task.detached { try store.removeExplicitly(); return true }.value
                },
                onlineCheck: .httpStatus { try await OpenAICostsClient().onlineStatus() },
            ),
        ]
    }

    private static var sonioxEntry: ProviderKeyEntry {
        let store = SonioxCredentialStore()
        return ProviderKeyEntry(
            id: "soniox", providerID: "soniox", providerTitle: "Soniox",
            title: String(localized: "Soniox-API-Schlüssel (schnelle Cloud-Erkennung)", bundle: .main),
            placeholder: "snx_…", usageAccountID: accountID("6E1A3C5B-0B7E-4F43-9D1E-3F0C8B5E1A02"),
            isConfigured: { try await Task.detached { try store.isConfigured() }.value },
            saveConfirmed: { value in
                let confirmed = try await Task.detached { try store.save(value); return true }.value
                await AppProviderKeyPresence.cache.refresh()
                return confirmed
            },
            removeConfirmed: AppProviderKeyPresence.refreshing {
                try await Task.detached { try store.removeExplicitly(); return true }.value
            },
            onlineCheck: .httpStatus { try await store.onlineStatus() },
        )
    }

    private static var openRouterEntry: ProviderKeyEntry {
        let store = JevCredentialStore()
        return ProviderKeyEntry(
            id: "openrouter", providerID: "openrouter", providerTitle: "OpenRouter",
            title: String(localized: "API-Schlüssel für Jev", bundle: .main), placeholder: "sk-or-…",
            usageAccountID: AppDecisionServices.usageSource.account.id,
            isConfigured: { try await Task.detached { try store.isConfigured() }.value },
            saveConfirmed: { value in
                try await Task.detached { try store.save(value); return true }.value
            },
            removeConfirmed: {
                try await Task.detached { try store.removeExplicitly(); return true }.value
            },
            onlineCheck: .httpStatus { try await OpenRouterBalanceClient().onlineStatus() },
        )
    }

    private static func installBudgetAccounts() {
        CockpitProviderBudgetAccounts.entries = [
            ProviderBudgetAccountEntry(
                id: OpenAIAPIBalanceConfirmation.accountID, title: "OpenAI API",
                balance: { OpenAIAPIBalanceConfirmation.read() },
                confirm: { text in
                    let value = try OpenAIAPIBalanceConfirmation.confirm(text: text)
                    CockpitProviderBudgetRefresh.changed(value.accountID)
                    return value
                },
                clear: {
                    OpenAIAPIBalanceConfirmation.clear()
                    CockpitProviderBudgetRefresh.changed(OpenAIAPIBalanceConfirmation.accountID)
                },
            ),
        ]
    }

    private static func accountID(_ value: String) -> AccountID? {
        UUID(uuidString: value).map { AccountID(rawValue: $0) }
    }
}
