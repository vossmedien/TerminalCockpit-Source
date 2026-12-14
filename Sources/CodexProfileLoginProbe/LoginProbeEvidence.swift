import CodexRuntime
import Darwin
import Foundation

struct LoginProbeEvidence: Codable, Sendable {
    let schemaVersion: Int
    let completedAt: Date
    let passed: Bool
    let cliVersion: String
    let officialExecutableValidated: Bool
    let freshProfileAtStart: Bool
    let deviceCodeLoginStarted: Bool
    let deviceCodeLoginCompleted: Bool
    let authenticated: Bool
    let accountTypePresent: Bool
    let credentialsAreProfileLocal: Bool
    let credentialsAreRegularFile: Bool
    let credentialsOwnerMatches: Bool
    let credentialsLinkCountOne: Bool
    let credentialsMode0600: Bool
    let containsEmailOrTokens: Bool

    static func validated(
        cliVersion: String,
        authentication: LoginAuthenticationEvidence,
        credentials: CodexCredentialsFileMetadata,
    ) -> Self {
        let ownerMatches = credentials.ownerID == getuid()
        let linkCountOne = credentials.linkCount == 1
        let mode0600 = credentials.permissions == 0o600
        return Self(
            schemaVersion: 3,
            completedAt: Date(),
            passed: !cliVersion.isEmpty
                && authentication.freshProfileAtStart
                && authentication.deviceCodeLoginStarted
                && authentication.deviceCodeLoginCompleted
                && authentication.accountTypePresent
                && ownerMatches
                && linkCountOne
                && mode0600,
            cliVersion: cliVersion,
            officialExecutableValidated: true,
            freshProfileAtStart: authentication.freshProfileAtStart,
            deviceCodeLoginStarted: authentication.deviceCodeLoginStarted,
            deviceCodeLoginCompleted: authentication.deviceCodeLoginCompleted,
            authenticated: true,
            accountTypePresent: authentication.accountTypePresent,
            credentialsAreProfileLocal: true,
            credentialsAreRegularFile: true,
            credentialsOwnerMatches: ownerMatches,
            credentialsLinkCountOne: linkCountOne,
            credentialsMode0600: mode0600,
            containsEmailOrTokens: false,
        )
    }
}

struct LoginAuthenticationEvidence: Sendable {
    let freshProfileAtStart: Bool
    let deviceCodeLoginStarted: Bool
    let deviceCodeLoginCompleted: Bool
    let accountTypePresent: Bool
}
