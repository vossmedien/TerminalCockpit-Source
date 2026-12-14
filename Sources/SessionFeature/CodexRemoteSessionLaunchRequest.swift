import CodexAPI
import CoreDomain
import Foundation

public struct CodexRemoteSessionLaunchRequest: Sendable {
    public let session: CodexCreatedSession
    public let accountID: AccountID
    public let configuration: SessionPresentationMetadata
    public let arguments: [String]
    public let environment: [String: String]

    public init(
        session: CodexCreatedSession, accountID: AccountID, configuration: SessionPresentationMetadata,
        arguments: [String], environment: [String: String],
    ) {
        self.session = session
        self.accountID = accountID
        self.configuration = configuration
        self.arguments = arguments
        self.environment = environment
    }
}
