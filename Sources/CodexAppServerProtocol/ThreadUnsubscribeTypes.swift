import Foundation

public enum ThreadUnsubscribeStatus: String, Codable, Equatable, Sendable {
    case notLoaded
    case notSubscribed
    case unsubscribed
}

public struct ThreadUnsubscribeResponse: Codable, Equatable, Sendable {
    public let status: ThreadUnsubscribeStatus

    public init(status: ThreadUnsubscribeStatus) {
        self.status = status
    }
}

public struct ThreadClosedNotification: Codable, Equatable, Sendable {
    public let threadId: String

    public init(threadId: String) {
        self.threadId = threadId
    }
}
