import AntigravityAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import TerminalAPI

/// Choice collected for a Google AI / Antigravity launch with explicit native agent mode.
struct AntigravityModeSessionChoice: Sendable {
    let accountID: AccountID
    let model: String
    let effort: String
    let permissions: SessionPermissionConfiguration
    let workingDirectory: String
    let agentMode: NativeAgentMode
    let skipInterview: Bool

    init(
        accountID: AccountID,
        model: String,
        effort: String,
        permissions: SessionPermissionConfiguration,
        workingDirectory: String,
        agentMode: NativeAgentMode = .standard,
        skipInterview: Bool = true,
    ) {
        self.accountID = accountID
        self.model = model
        self.effort = effort
        self.permissions = permissions
        self.workingDirectory = workingDirectory
        self.agentMode = agentMode
        self.skipInterview = skipInterview
    }

    var baseChoice: AntigravitySessionChoice {
        AntigravitySessionChoice(
            accountID: accountID,
            model: model,
            effort: effort,
            permissions: permissions,
            workingDirectory: workingDirectory,
        )
    }
}

extension AntigravitySessionSupport {
    static func modeConfiguration(
        _ choice: AntigravityModeSessionChoice,
        directory: URL,
        conversationID: String? = nil,
        initialPrompt: String? = nil,
        tileID: SessionID,
    ) async throws -> TerminalLaunchConfiguration {
        let formattedPrompt = initialPrompt.map {
            AntigravityLaunchPlanner.formattedPrompt(
                $0,
                mode: choice.agentMode,
                skipInterview: choice.skipInterview,
            )
        }
        let isolatedHome = await MainActor.run {
            AntigravityAccountsController.shared.isolatedHome(for: choice.accountID)
        }
        return try await Task.detached(priority: .userInitiated) {
            try buildModeLaunchConfiguration(
                choice, directory: directory, isolatedHome: isolatedHome,
                conversationID: conversationID, formattedPrompt: formattedPrompt, tileID: tileID,
            )
        }.value
    }

    private static func buildModeLaunchConfiguration(
        _ choice: AntigravityModeSessionChoice,
        directory: URL,
        isolatedHome: URL?,
        conversationID: String?,
        formattedPrompt: String?,
        tileID: SessionID,
    ) throws -> TerminalLaunchConfiguration {
        var baseEnvironment = ProcessInfo.processInfo.environment
        baseEnvironment[DelegationInbox.sessionKey] = tileID.rawValue.uuidString.lowercased()
        baseEnvironment["TERMINAL_COCKPIT_ACCOUNT_ID"] = choice.accountID.rawValue.uuidString.lowercased()
        baseEnvironment[DelegationInbox.environmentKey] = DelegationInbox.standard.directory.path
        guard let executable = AntigravityExecutableLocator.locate(environment: baseEnvironment) else {
            throw AntigravitySessionError.executableMissing
        }
        if let isolatedHome {
            try AntigravityAccountFolders.prepareIsolatedHome(
                at: isolatedHome,
                accountEnvironment: [
                    "TERMINAL_COCKPIT_ACCOUNT_ID": choice.accountID.rawValue.uuidString.lowercased(),
                    DelegationInbox.environmentKey: DelegationInbox.standard.directory.path,
                ],
            )
        }
        let request = AntigravitySessionLaunchRequest(
            workingDirectory: directory, isolatedHome: isolatedHome, model: choice.model,
            effort: choice.effort, conversationID: conversationID, permissions: choice.permissions,
            initialPrompt: formattedPrompt, agentMode: choice.agentMode, skipInterview: choice.skipInterview,
        )
        let base = AntigravityLaunchPlanner().makeConfiguration(
            for: request, executable: executable, environment: baseEnvironment,
        )
        return base.persisting(TerminalPersistence(key: tileID.rawValue.uuidString.lowercased()))
    }
}
