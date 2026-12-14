import CoreDomain
import Foundation

extension IsolatedOrchestrationRuntime {
    /// The coordinator owns its own backend identity; it never impersonates a workspace tile.
    static func coordinatorBoundDelegationProfile(
        _ source: CodexOrchestrationProfile, sourceID: UUID,
    ) -> CodexOrchestrationProfile {
        let commandKey = "mcp_servers.terminal_cockpit.command="
        guard source.profile.extraArguments.indices.contains(where: { index in
            source.profile.extraArguments[index] == "-c" && index + 1 < source.profile.extraArguments.endIndex
                && source.profile.extraArguments[index + 1].hasPrefix(commandKey)
        }) else { return source }
        var profile = source.profile
        let key = "mcp_servers.terminal_cockpit.env.\(OrchestrationCoordinatorSourceBinding.environmentKey)="
        profile.extraArguments += ["-c", key + "\"\(sourceID.uuidString)\""]
        return .init(
            accountID: source.accountID, executableURL: source.executableURL, profile: profile,
            expectedProviderAccountID: source.expectedProviderAccountID,
        )
    }

    /// Only an isolated session backend can carry a session-bound Cockpit MCP identity. The
    /// account-wide catalog/source backend remains unbound because it serves several sessions.
    static func sessionBoundDelegationProfile(
        _ source: CodexOrchestrationProfile, sessionID: SessionID,
    ) -> CodexOrchestrationProfile {
        let commandKey = "mcp_servers.terminal_cockpit.command="
        guard source.profile.extraArguments.indices.contains(where: { index in
            source.profile.extraArguments[index] == "-c" && index + 1 < source.profile.extraArguments.endIndex
                && source.profile.extraArguments[index + 1].hasPrefix(commandKey)
        }) else { return source }
        var profile = source.profile
        let sessionKey = "mcp_servers.terminal_cockpit.env.TERMINAL_COCKPIT_SESSION_ID="
        profile.extraArguments += ["-c", sessionKey + "\"\(sessionID.rawValue.uuidString)\""]
        return .init(
            accountID: source.accountID, executableURL: source.executableURL, profile: profile,
            expectedProviderAccountID: source.expectedProviderAccountID,
        )
    }
}
