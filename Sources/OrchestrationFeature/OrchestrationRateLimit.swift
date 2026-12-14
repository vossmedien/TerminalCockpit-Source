import CoreDomain
import Foundation

/// A 429 on the coordinator: the account it actually ran on and whether it ran as the Claude coordinator.
public struct OrchestrationRateLimit: Equatable, Sendable {
    public let accountID: AccountID
    public let claude: Bool
    public let at: Date

    public init(accountID: AccountID, claude: Bool, at: Date) {
        self.accountID = accountID
        self.claude = claude
        self.at = at
    }
}
