import CockpitInboxFeature
import CoreDomain
import Foundation
import OpenCodeAdapter
import OrchestrationFeature
import PersistenceAPI

/// Persistent project-wide worker account binding (TC#306): when set, every delegation in that project
/// runs exclusively on the bound account and its provider — regardless of task class (`mechanical`
/// included) or `model_reason`. If the bound account cannot take the work, the Cockpit declines visibly
/// instead of switching to another account or provider.
enum CockpitProjectAccountBindingStore {
    static let key = "cockpit.projects.account-bindings"

    static func accountID(for projectID: ProjectID, defaults: UserDefaults = .cockpit) -> AccountID? {
        guard let stored = defaults.dictionary(forKey: key) as? [String: String] else { return nil }
        let wanted = projectID.rawValue.uuidString
        let raw = stored[wanted.lowercased()] ?? stored[wanted]
            ?? stored.first { $0.key.caseInsensitiveCompare(wanted) == .orderedSame }?.value
        return raw.flatMap(UUID.init(uuidString:)).map(AccountID.init(rawValue:))
    }

    /// `nil` removes the project's binding, returning delegations to normal automatic routing.
    static func set(_ accountID: AccountID?, for projectID: ProjectID, defaults: UserDefaults = .cockpit) {
        var stored = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        let wanted = projectID.rawValue.uuidString
        for existing in stored.keys where existing.caseInsensitiveCompare(wanted) == .orderedSame {
            stored[existing] = nil
        }
        if let accountID {
            stored[wanted.lowercased()] = accountID.rawValue.uuidString.lowercased()
        }
        if stored.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(stored, forKey: key)
        }
    }

    static func all(defaults: UserDefaults = .cockpit) -> [ProjectID: AccountID] {
        guard let stored = defaults.dictionary(forKey: key) as? [String: String] else { return [:] }
        var result: [ProjectID: AccountID] = [:]
        for (rawProject, rawAccount) in stored {
            guard let projectUUID = UUID(uuidString: rawProject),
                  let accountUUID = UUID(uuidString: rawAccount) else { continue }
            result[ProjectID(rawValue: projectUUID)] = AccountID(rawValue: accountUUID)
        }
        return result
    }
}

/// Pure enforcement rules for a project-wide account binding (TC#306).
enum CockpitProjectAccountBinding {
    struct Resolved: Equatable, Sendable {
        let accountID: AccountID
        let provider: WorkerProvider
        let alias: String?

        var label: String {
            let id = accountID.rawValue.uuidString
            guard let alias = alias?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty else {
                return id
            }
            return "\(alias) (\(id))"
        }
    }

    /// Validates `request` against `binding` and pins `provider` and `account` to the bound account.
    /// Conflicting explicit provider or account specifications are visibly refused.
    static func enforce(
        _ request: DelegationRequest,
        binding: Resolved?,
        resolveRequestedAccount: (String, String?) -> AccountID?,
    ) throws -> (request: DelegationRequest, note: String?) {
        guard let binding else { return (request, nil) }
        let namedProvider = request.provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !namedProvider.isEmpty, namedProvider != "auto", namedProvider != binding.provider.rawValue {
            throw WorkerUnavailable(reason: "Projektweite Kontobindung erlaubt nur \(binding.provider.title) "
                + "(Konto \(binding.label)); angefragter Anbieter \(namedProvider) abgelehnt. Nichts gestartet.")
        }
        if let requestedAccount = request.account?.trimmingCharacters(in: .whitespacesAndNewlines),
           !requestedAccount.isEmpty {
            let resolved = resolveRequestedAccount(requestedAccount, request.provider)
            guard resolved == binding.accountID else {
                throw WorkerUnavailable(reason: "Projektweite Kontobindung erlaubt nur Konto \(binding.label) "
                    + "(\(binding.provider.title)); angefragtes Konto \(requestedAccount) abgelehnt. "
                    + "Nichts gestartet.")
            }
        }
        var pinned = request
        pinned.provider = binding.provider.rawValue
        pinned.account = binding.accountID.rawValue.uuidString
        let note = "Projektweite Kontobindung: \(binding.provider.title)-Konto \(binding.label)."
        return (pinned, note)
    }

    static func missingAccountError(_ accountID: AccountID) -> WorkerUnavailable {
        WorkerUnavailable(reason: "Projektweite Kontobindung \(accountID.rawValue.uuidString) verweist auf kein "
            + "bekanntes Konto. Nichts gestartet.")
    }

    static func unavailableError(_ binding: Resolved, cause: String) -> WorkerUnavailable {
        let cleaned = cause.replacingOccurrences(of: " Nichts gestartet.", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return WorkerUnavailable(reason: "Projektweite Kontobindung an \(binding.provider.title)-Konto "
            + "\(binding.label) nicht erfüllbar (\(cleaned)). Kein Ausweichen auf einen anderen Anbieter oder "
            + "ein anderes Konto. Nichts gestartet.")
    }

    /// Whether a delegation carries a strict provider or account commitment that saving mode must never
    /// silently rewrite to a different provider: a project binding, a named account or an explicit
    /// provider, with or without `model_reason` (TC#314).
    static func hasStrictProviderOrAccount(
        _ request: DelegationRequest, projectBinding: Resolved?,
    ) -> Bool {
        if projectBinding != nil {
            return true
        }
        if let account = request.account?.trimmingCharacters(in: .whitespacesAndNewlines), !account.isEmpty {
            return true
        }
        return WorkerTaskClassRouting.isExplicitProvider(request.provider)
    }
}

extension CockpitRootView {
    /// Resolves the project's strict account binding, or throws if it points to an unknown account.
    func projectAccountBinding(
        for projectID: ProjectID,
        defaults: UserDefaults = .cockpit,
        openCodeDefaults: UserDefaults = .cockpit,
    ) throws -> CockpitProjectAccountBinding.Resolved? {
        guard let boundID = CockpitProjectAccountBindingStore.accountID(for: projectID, defaults: defaults) else {
            return nil
        }
        if let claude = ClaudeAccountsController.shared.account(boundID) {
            return .init(accountID: claude.id, provider: .claude, alias: claude.alias)
        }
        if let managed = accountController.accounts.first(where: { $0.id == boundID }) {
            let provider: WorkerProvider = managed.usageProvider == .deepseek ? .deepseek : .codex
            return .init(accountID: managed.id, provider: provider, alias: managed.alias)
        }
        let openCodeAccounts = OpenCodeAccountStore.load(openCodeDefaults)
        if let openCode = openCodeAccounts.first(where: { $0.id == boundID }) {
            return .init(accountID: openCode.id, provider: .opencode, alias: openCode.alias)
        }
        throw CockpitProjectAccountBinding.missingAccountError(boundID)
    }

    /// Enforces any project-wide account binding on `request`, returning the pinned request and routing note.
    func applyProjectAccountBinding(
        _ request: DelegationRequest,
        projectID: ProjectID,
        defaults: UserDefaults = .cockpit,
        openCodeDefaults: UserDefaults = .cockpit,
    ) throws -> (request: DelegationRequest, binding: CockpitProjectAccountBinding.Resolved?, note: String?) {
        let binding = try projectAccountBinding(
            for: projectID, defaults: defaults, openCodeDefaults: openCodeDefaults,
        )
        let enforced = try CockpitProjectAccountBinding.enforce(request, binding: binding) { reference, provider in
            self.resolveRequestedAccountID(reference, provider: provider, openCodeDefaults: openCodeDefaults)
        }
        return (enforced.request, binding, enforced.note)
    }

    struct LeadRoutingPrep {
        let stated: DelegationRequest
        let ignored: String?
        let projectBinding: CockpitProjectAccountBinding.Resolved?
        let bindingNote: String?
        let strictBinding: Bool
    }

    /// Prepares a lead delegation request with project account binding, availability fallback and model choice.
    func prepareLeadDelegationRouting(
        _ original: DelegationRequest, projectID: ProjectID,
    ) throws -> LeadRoutingPrep {
        let (boundRequest, projectBinding, bindingNote) = try applyProjectAccountBinding(original, projectID: projectID)
        let available = withAvailableRequestedAccount(boundRequest, projectBinding: projectBinding?.accountID)
        let (stated, ignored) = Self.leadModelChoice(available)
        let strictBinding = CockpitProjectAccountBinding.hasStrictProviderOrAccount(
            original, projectBinding: projectBinding,
        )
        return LeadRoutingPrep(
            stated: stated, ignored: ignored, projectBinding: projectBinding, bindingNote: bindingNote,
            strictBinding: strictBinding,
        )
    }

    func bindSessionDelegation(
        _ action: inout OrchestratorAction, request: DelegationRequest, requester: WorkspaceSession,
    ) async throws {
        let (boundRequest, projectBinding, _) = try applyProjectAccountBinding(
            Self.externalBindingRequest(request), projectID: requester.projectID,
        )
        if let projectBinding {
            action.provider = projectBinding.provider.rawValue
            action.account = projectBinding.accountID.rawValue.uuidString
        }
        try await bindDelegationAccount(
            &action, request: boundRequest, parent: requester, projectBinding: projectBinding,
        )
    }

    /// Binds an external delegation to its project's account binding; false when the project has none.
    func bindProjectBoundExternalAccount(
        _ action: inout OrchestratorAction, request: DelegationRequest, project: PersistedProject,
    ) async throws -> Bool {
        let (boundRequest, projectBinding, _) = try applyProjectAccountBinding(request, projectID: project.id)
        guard let projectBinding else { return false }
        action.provider = projectBinding.provider.rawValue
        action.account = projectBinding.accountID.rawValue.uuidString
        try await bindDelegationAccount(&action, request: boundRequest, parent: nil, projectBinding: projectBinding)
        return true
    }

    private func resolveRequestedAccountID(
        _ reference: String, provider: String?, openCodeDefaults: UserDefaults,
    ) -> AccountID? {
        if let named = provider.flatMap(WorkerProvider.init(rawValue:)) {
            if named == .opencode {
                return try? Self.openCodeWorkerAccount(reference, defaults: openCodeDefaults)
            }
            return try? workerAccountReference(reference, provider: named)
        }
        if let claude = claudeControlAccount(reference) {
            return claude.id
        }
        if let managed = try? controlAccount(reference) {
            return managed.id
        }
        return try? Self.openCodeWorkerAccount(reference, defaults: openCodeDefaults)
    }
}
