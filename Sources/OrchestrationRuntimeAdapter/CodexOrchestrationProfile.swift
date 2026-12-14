import CodexRuntime
import CoreDomain
import Foundation

public struct CodexOrchestrationProfile: Equatable, Sendable {
    public let accountID: AccountID
    public let executableURL: URL
    public let profile: CodexRuntimeProfile
    public let expectedProviderAccountID: String?

    public init(
        accountID: AccountID, executableURL: URL, profile: CodexRuntimeProfile,
        expectedProviderAccountID: String? = nil,
    ) {
        self.accountID = accountID
        self.executableURL = executableURL
        self.profile = profile
        self.expectedProviderAccountID = expectedProviderAccountID
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.accountID == rhs.accountID
            && lhs.expectedProviderAccountID == rhs.expectedProviderAccountID
            && lhs.executableURL.standardizedFileURL == rhs.executableURL.standardizedFileURL
            && lhs.profile.homeDirectory.standardizedFileURL == rhs.profile.homeDirectory.standardizedFileURL
            && lhs.profile.sqliteDirectory.standardizedFileURL == rhs.profile.sqliteDirectory.standardizedFileURL
            && lhs.profile.historyDirectory.standardizedFileURL == rhs.profile.historyDirectory.standardizedFileURL
            && lhs.profile.logDirectory.standardizedFileURL == rhs.profile.logDirectory.standardizedFileURL
            && lhs.profile.overridesSQLiteDirectory == rhs.profile.overridesSQLiteDirectory
            && lhs.profile.homeOwnership == rhs.profile.homeOwnership
            && lhs.profile.extraArguments == rhs.profile.extraArguments
    }
}
