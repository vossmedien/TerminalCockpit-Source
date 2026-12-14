import CockpitInboxFeature
import CoreDomain
import Foundation
import OpenCodeAdapter

/// Resolves provider and account of a `laufzeit_wechseln` action without guessing: a named account
/// must exist exactly once and belong to the named provider; without an account the session keeps
/// its own (same provider), returns to its former thread's account, or uses the provider's only
/// usable account.
struct RuntimeControlResolver {
    struct Account: Equatable {
        let id: AccountID
        let alias: String
        let provider: RuntimeProviderID
        let isUsable: Bool
    }

    struct Failure: Error, Equatable {
        let message: String
    }

    let accounts: [Account]

    func resolve(
        provider named: String?, account reference: String?, current: SessionRuntimeTarget, origin: AccountID?,
    ) throws -> (provider: RuntimeProviderID, accountID: AccountID) {
        let explicit = try reference.map(account(named:))
        let provider = try named.map(Self.provider(named:)) ?? explicit?.provider ?? current.provider
        if let explicit {
            guard explicit.provider == provider else {
                throw Failure(message: "Der Account \(explicit.alias) gehört nicht zum Anbieter \(provider).")
            }
            guard explicit.isUsable else { throw Failure(message: "Der Account \(explicit.alias) ist nicht nutzbar.") }
            return (provider, explicit.id)
        }
        if provider == current.provider {
            return (provider, current.accountID)
        }
        let usable = accounts.filter { $0.provider == provider && $0.isUsable }
        if let origin, usable.contains(where: { $0.id == origin }) {
            return (provider, origin)
        }
        guard usable.count == 1, let only = usable.first else {
            throw Failure(message: "Account für \(provider) nicht eindeutig; bitte Account-ID nennen.")
        }
        return (provider, only.id)
    }

    /// "openai" and "gpt" mean the Codex runtime; everything else is taken as the provider's name.
    static func provider(named name: String) throws -> RuntimeProviderID {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { throw Failure(message: "Anbieter fehlt.") }
        return switch normalized {
        case "openai", "gpt", "codex": .codex
        case "claude code", "anthropic", "claude": .claude
        case "antigravity", "google", "google ai", "agy": .antigravity
        default: RuntimeProviderID(rawValue: normalized)
        }
    }

    private func account(named reference: String) throws -> Account {
        let name = reference.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var matches = accounts
            .filter { $0.id.rawValue.uuidString.lowercased() == name || $0.alias.lowercased() == name }
        if matches.isEmpty, ["claude", "claude code"].contains(name) {
            matches = accounts.filter { $0.provider == .claude }
        }
        guard !name.isEmpty, matches.count == 1, let match = matches.first else {
            throw Failure(message: "Account nicht eindeutig. Bitte einen vorhandenen Account mit Name oder ID nennen.")
        }
        return match
    }
}

extension RuntimeControlResolver {
    /// The login accounts plus the listed OpenCode accounts the control sheet offers; leaving them
    /// out made every central switch fail as "not unique".
    static func addingOpenCode(
        _ accounts: [Account], installed: Bool = OpenCodeSessionSupport.isInstalled,
        openCodeAccounts: [OpenCodeAccountIdentity] = OpenCodeAccountStore.load(),
    ) -> [Account] {
        guard installed else { return accounts }
        return accounts + openCodeAccounts.map { account in
            Account(id: account.id, alias: account.alias, provider: .openCode, isUsable: true)
        }
    }

    static func addingAntigravity(
        _ accounts: [Account],
        antigravityAccounts: [Account],
    ) -> [Account] {
        accounts + antigravityAccounts
    }
}
