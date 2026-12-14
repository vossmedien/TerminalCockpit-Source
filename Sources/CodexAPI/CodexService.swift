import CoreDomain

public protocol CodexService: Sendable {
    func accountIsAvailable(_ accountID: AccountID) async -> Bool
}
