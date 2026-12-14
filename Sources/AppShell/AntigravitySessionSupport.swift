import AntigravityAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import TerminalAPI
import UsageFeature

/// Choice collected in `ModelSelectionSheet` to start a Google AI / Antigravity CLI session.
struct AntigravitySessionChoice {
    let accountID: AccountID
    let model: String
    let effort: String
    let permissions: SessionPermissionConfiguration
    let workingDirectory: String
    var agentMode: NativeAgentMode = .standard
    var skipInterview = false
}

enum AntigravitySessionError: LocalizedError {
    case executableMissing

    var errorDescription: String? {
        switch self {
        case .executableMissing:
            String(
                localized: "Antigravity CLI (Befehl „agy“) wurde nicht gefunden.",
                bundle: .main,
            )
        }
    }
}

/// Bridges `AntigravityAdapter` with `AppShell` without putting process or file I/O on the UI thread.
enum AntigravitySessionSupport {
    static let accountName = "Google AI (Antigravity)"
    static let defaultEffort = "high"

    static func isAntigravityAccount(_ id: AccountID, defaults: UserDefaults = .cockpit) -> Bool {
        AntigravityAccountStore.isAntigravityAccount(id, defaults: defaults)
    }

    static func alias(of id: AccountID, defaults: UserDefaults = .cockpit) -> String {
        AntigravityAccountStore.alias(of: id, defaults: defaults) ?? accountName
    }

    static func configuration(
        accountID: AccountID,
        directory: URL,
        model: String?,
        effort: String?,
        conversationID: String?,
        permissions: SessionPermissionConfiguration,
        initialPrompt: String? = nil,
        tileID: SessionID,
    ) async throws -> TerminalLaunchConfiguration {
        let isolatedHome = await MainActor.run {
            AntigravityAccountsController.shared.isolatedHome(for: accountID)
        }
        return try await Task.detached(priority: .userInitiated) {
            var baseEnvironment = ProcessInfo.processInfo.environment
            baseEnvironment[DelegationInbox.sessionKey] = tileID.rawValue.uuidString.lowercased()
            baseEnvironment["TERMINAL_COCKPIT_ACCOUNT_ID"] = accountID.rawValue.uuidString.lowercased()
            baseEnvironment[DelegationInbox.environmentKey] = DelegationInbox.standard.directory.path
            guard let executable = AntigravityExecutableLocator.locate(environment: baseEnvironment) else {
                throw AntigravitySessionError.executableMissing
            }
            if let isolatedHome {
                try AntigravityAccountFolders.prepareIsolatedHome(
                    at: isolatedHome,
                    accountEnvironment: [
                        "TERMINAL_COCKPIT_ACCOUNT_ID": accountID.rawValue.uuidString.lowercased(),
                        DelegationInbox.environmentKey: DelegationInbox.standard.directory.path,
                    ],
                )
            }
            let request = AntigravitySessionLaunchRequest(
                workingDirectory: directory,
                isolatedHome: isolatedHome,
                model: model,
                effort: effort,
                conversationID: conversationID,
                permissions: permissions,
                initialPrompt: initialPrompt,
            )
            let base = AntigravityLaunchPlanner().makeConfiguration(
                for: request, executable: executable, environment: baseEnvironment,
            )
            return base.persisting(TerminalPersistence(key: tileID.rawValue.uuidString.lowercased()))
        }.value
    }

    static func title(for model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Antigravity" : trimmed
    }

    nonisolated static func probeRemaining(_ state: AntigravityAuthState?) -> Double? {
        guard case let .signedIn(report) = state else { return nil }
        let primary = [report.geminiFiveHour, report.geminiWeekly].compactMap { $0?.remainingPercent }
        return primary.min() ?? report.windows.map(\.remainingPercent).min()
    }

    @MainActor
    static func remaining(_ accountID: AccountID, usage: AccountUsageState?) -> Double? {
        CockpitAccountWorkReserve.remaining(usage)
            ?? probeRemaining(AntigravityAccountsController.shared.authStates[accountID])
    }

    @MainActor
    static func nonClaudeRemaining(_ accountID: AccountID, usage: AccountUsageState?) -> Double? {
        isAntigravityAccount(accountID)
            ? remaining(accountID, usage: usage)
            : CockpitAccountWorkReserve.remaining(usage)
    }
}

extension WorkspaceSession {
    nonisolated var isAntigravitySession: Bool {
        provider == .antigravity
    }
}
