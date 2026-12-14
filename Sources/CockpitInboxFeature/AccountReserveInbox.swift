import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// Sets one account's work reserve, asked for by an external agent the user allowed to steer
/// sessions. The app applies it through the same setter as the account settings.
public struct AccountReserveRequest: Codable, Equatable, Sendable, Identifiable {
    public static let percentRange = 0 ... 100

    public let id: String
    /// The account's ID or its exact alias.
    public let account: String
    /// 0 switches the reserve off.
    public let percent: Int
    /// The declared external agent, kept for the audit line.
    public let agent: String
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString.lowercased(), account: String, percent: Int, agent: String,
        createdAt: Date = Date(),
    ) {
        self.id = id
        self.account = account
        self.percent = percent
        self.agent = agent
        self.createdAt = createdAt
    }
}

public extension DelegationInbox {
    static let accountReservePrefix = "account-reserve-request-"

    func submit(_ request: AccountReserveRequest) throws {
        let account = request.account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ExternalDelegationReceipt.isValidAgentID(request.agent),
              AccountReserveRequest.percentRange.contains(request.percent),
              !account.isEmpty, account.utf8.count <= 200 else { throw RuntimeControlInboxError.invalid }
        try submitRuntimeControl(request, id: request.id, prefix: Self.accountReservePrefix)
    }

    func pendingAccountReserveRequests() -> [AccountReserveRequest] {
        pendingRuntimeControls(prefix: Self.accountReservePrefix).sorted { $0.createdAt < $1.createdAt }
    }

    func claimAccountReserveRequest(_ request: AccountReserveRequest) throws -> Bool {
        try claimRuntimeControl(request, id: request.id, prefix: Self.accountReservePrefix)
    }

    func isAccountReserveWaiting(_ requestID: String) -> Bool {
        runtimeControlWaiting(requestID, prefix: Self.accountReservePrefix)
    }
}
