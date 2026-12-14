import CoreDomain
import Foundation
import PersistenceAPI
import SessionFeature

/// The settings of the last session started through the selection sheet, remembered per project
/// (with the most recent one as fallback) so the next session can start without the sheet.
struct CockpitLastSessionSettings: Codable, Equatable {
    static let key = "cockpit.sessions.last-new-session-settings"
    static let globalKey = "*"

    let accountID: AccountID
    let model: String
    let reasoningEffort: String
    let permissions: SessionPermissionConfiguration
    let memory: MemoryPackConfiguration
    /// `nil` for Codex (and DeepSeek through Codex), ``claudeProvider`` for Claude Code.
    var provider: String?

    static let claudeProvider = "claude"

    var isClaude: Bool {
        provider == Self.claudeProvider
    }

    var selection: SessionModelSelection {
        SessionModelSelection(model: model, reasoningEffort: reasoningEffort)
    }

    static func load(
        for projectID: ProjectID, includingGlobalFallback: Bool = true, defaults: UserDefaults = .cockpit,
    ) -> Self? {
        let stored = all(defaults)
        return stored[projectID.rawValue.uuidString] ?? (includingGlobalFallback ? stored[globalKey] : nil)
    }

    static func remember(_ settings: Self, for projectID: ProjectID, defaults: UserDefaults = .cockpit) {
        var stored = all(defaults)
        stored[projectID.rawValue.uuidString] = settings
        stored[globalKey] = settings
        if let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: key)
        }
    }

    /// A confirmed transfer updates this project's remembered starts, preserving unrelated projects.
    static func rebindAccount(
        from source: AccountID, to target: AccountID, for project: ProjectID, defaults: UserDefaults = .cockpit,
    ) {
        guard source != target else { return }
        var stored = all(defaults)
        var changed = false
        for key in [project.rawValue.uuidString, globalKey] {
            guard let settings = stored[key], settings.accountID == source, !settings.isClaude else { continue }
            stored[key] = Self(
                accountID: target, model: settings.model, reasoningEffort: settings.reasoningEffort,
                permissions: settings.permissions, memory: settings.memory, provider: settings.provider,
            )
            changed = true
        }
        if changed, let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: key)
        }
    }

    private static func all(_ defaults: UserDefaults) -> [String: Self] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: Self].self, from: data)) ?? [:]
    }
}

extension CockpitRootView {
    /// Normal creation always begins with the task; remembered settings remain optional overrides.
    func startNewSessionWithLastSettings(in project: PersistedProject) {
        requestNewSession(in: project)
    }

    func lastSessionSettingsSummary(for project: PersistedProject) -> String? {
        guard let settings = CockpitLastSessionSettings.load(for: project.id), canReuse(settings) else { return nil }
        let account = settings.isClaude
            ? ClaudeAccountsController.shared.account(settings.accountID)?.alias
            : accountController.accounts.first { $0.id == settings.accountID }?.alias
        let model = settings.isClaude ? "Claude \(ClaudeSessionSupport.title(for: settings.model))" : settings.model
        return [model, settings.reasoningEffort, account ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func canReuse(_ settings: CockpitLastSessionSettings) -> Bool {
        if settings.isClaude {
            return ClaudeAccountsController.shared.account(settings.accountID) != nil
        }
        return accountController.accounts.contains { $0.id == settings.accountID && $0.status.permitsSessionCreation }
    }
}
