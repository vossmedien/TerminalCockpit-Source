import AntigravityAdapter
import CoreDomain
import Foundation
import OpenCodeAdapter
import PersistenceAPI

/// Shared pieces of every worker start's account and launch binding.
extension CockpitRootView {
    /// A named account of the worker's own provider: Claude's list, OpenCode's listed accounts, else
    /// the managed Codex/DeepSeek accounts. Never another provider's account. Codex review 18.10.2026:
    /// the registry's OpenCode account went to the managed-account lookup and could not resolve.
    func workerAccountReference(_ reference: String, provider: WorkerProvider) throws -> AccountID {
        switch provider {
        case .claude:
            guard let account = claudeControlAccount(reference) else {
                throw OrchestratorActionError.providerUnavailable(provider.title)
            }
            return account.id
        case .opencode:
            return try Self.openCodeWorkerAccount(reference)
        case .antigravity:
            return try Self.antigravityWorkerAccount(reference)
        case .codex, .deepseek:
            return try controlAccount(reference).id
        }
    }

    static func antigravityWorkerAccount(_ reference: String, defaults: UserDefaults = .cockpit) throws -> AccountID {
        let needle = reference.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let accounts = AntigravityAccountStore.load(defaults)
        let matches = accounts.filter { account in
            let id = account.id.rawValue.uuidString.lowercased()
            return id == needle || account.alias.lowercased() == needle || (needle.count >= 6 && id.hasPrefix(needle))
        }
        guard matches.count == 1, let account = matches.first else {
            let name = reference.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NativeControlError(matches.isEmpty
                ? "Antigravity-Account „\(name)“ ist unbekannt. Nichts gestartet."
                : "Antigravity-Account „\(name)“ ist nicht eindeutig (\(matches.count) Treffer: "
                + matches.map { $0.id.rawValue.uuidString.lowercased() }.joined(separator: ", ")
                + "). Bitte Alias oder volle ID nennen. Nichts gestartet.")
        }
        return account.id
    }

    /// Exactly the OpenCode account a reference names (alias, full UUID or unique ID prefix); an
    /// unknown or ambiguous one is refused with its reason, never replaced by another account.
    static func openCodeWorkerAccount(_ reference: String, defaults: UserDefaults = .cockpit) throws -> AccountID {
        let matches = OpenCodeAccountStore.accounts(matching: reference, defaults: defaults)
        guard matches.count == 1, let account = matches.first else {
            let name = reference.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NativeControlError(matches.isEmpty
                ? "OpenCode-Account „\(name)“ ist unbekannt. Nichts gestartet."
                : "OpenCode-Account „\(name)“ ist nicht eindeutig (\(matches.count) Treffer: "
                + matches.map { $0.id.rawValue.uuidString.lowercased() }.joined(separator: ", ")
                + "). Bitte Alias oder volle ID nennen. Nichts gestartet.")
        }
        return account.id
    }

    /// The caller's own launch check, then the worker permissions still being the planned ones.
    func workerLaunchCheck(
        _ permissions: SessionPermissionConfiguration, _ projectID: ProjectID, _ tile: SessionID?,
        _ authorizeLaunch: (@MainActor () throws -> Void)?,
    ) -> @MainActor () throws -> Void {
        {
            try authorizeLaunch?()
            try Self.requireWorkerPermissions(
                permissions, current: orchestratorWorkerPermissions(for: projectID, sessionID: tile),
            )
        }
    }
}
