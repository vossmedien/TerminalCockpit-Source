import AntigravityAdapter
import Foundation
import OpenCodeAdapter
import OrchestrationFeature

extension CockpitRootView {
    func accountProvider(_ reference: String, openCodeDefaults: UserDefaults) -> String? {
        let managed = (try? controlAccount(reference)).map {
            $0.usageProvider == .deepseek ? WorkerProvider.deepseek : .codex
        }
        let claude = claudeControlAccount(reference) != nil
        let openCode = !claude && managed == nil
            && !OpenCodeAccountStore.accounts(matching: reference, defaults: openCodeDefaults).isEmpty
        let needle = reference.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let antigravity = !claude && managed == nil && !openCode && AntigravityAccountStore.load(openCodeDefaults)
            .contains { account in
                let id = account.id.rawValue.uuidString.lowercased()
                return id == needle || account.alias.lowercased() == needle
                    || (needle.count >= 6 && id.hasPrefix(needle))
            }
        return Self.accountProvider(
            claude: claude, managed: managed, openCode: openCode, antigravity: antigravity,
        )?.rawValue
    }

    /// The provider among Claude and the managed accounts only, as before OpenCode was resolved: for a
    /// setting such as the orchestrator account, where an OpenCode account names no worker provider.
    func managedAccountProvider(_ reference: String) -> String? {
        let managed = (try? controlAccount(reference)).map {
            $0.usageProvider == .deepseek ? WorkerProvider.deepseek : .codex
        }
        return Self.accountProvider(
            claude: claudeControlAccount(reference) != nil, managed: managed, openCode: false, antigravity: false,
        )?.rawValue
    }

    /// Claude and the managed accounts decide as before (both: none); OpenCode or Antigravity when neither knows it.
    static func accountProvider(
        claude: Bool, managed: WorkerProvider?, openCode: Bool, antigravity: Bool = false,
    ) -> WorkerProvider? {
        switch (claude, managed) {
        case (true, nil): .claude
        case let (false, .some(provider)): provider
        case (false, nil): openCode ? .opencode : (antigravity ? .antigravity : nil)
        case (true, .some): nil
        }
    }
}
