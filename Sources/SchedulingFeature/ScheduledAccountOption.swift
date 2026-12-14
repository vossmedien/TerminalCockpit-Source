import CoreDomain

public struct ScheduledAccountOption: Identifiable, Sendable {
    public let id: AccountID
    public let title: String
    public let provider: String

    public init(id: AccountID, title: String, provider: String) {
        self.id = id
        self.title = title
        self.provider = provider
    }
}
