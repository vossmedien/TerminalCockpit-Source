import Foundation

/// A model currently offered by the Mac for a user-requested summary. Provider is the runtime's raw ID.
public struct CompanionSummaryTarget: Codable, Equatable, Identifiable, Sendable {
    public let provider: String
    public let accountID: UUID
    public let account: String
    public let model: String
    public let title: String

    public init(provider: String, accountID: UUID, account: String, model: String, title: String) {
        self.provider = provider
        self.accountID = accountID
        self.account = account
        self.model = model
        self.title = title
    }

    public var id: String {
        "\(provider)|\(accountID.uuidString)|\(model)"
    }

    var isValid: Bool {
        [provider, account, model, title].allSatisfy {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

/// A summary belongs to one captured account/thread, even if the tile changes provider afterward.
public struct CompanionSessionSummary: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case running
        case completed
        case failed
        case cancelled
    }

    /// The initiating command's ID; cancellation addresses this exact generation.
    public let requestID: UUID
    public let sourceAccountID: UUID
    public let sourceThreadID: String
    public var status: Status = .running
    public var capturedAt: Date
    public var createdAt: Date?
    public let provider: String
    public let account: String
    public var model: String
    public var messageCount = 0
    public var omittedMessageCount = 0
    public var text: String?
    public var error: String?
    /// The actual available history boundary, including partial transcript reads when applicable.
    public var scope: String?

    public init(
        requestID: UUID, sourceAccountID: UUID, sourceThreadID: String, capturedAt: Date,
        provider: String, account: String, model: String,
    ) {
        self.requestID = requestID
        self.sourceAccountID = sourceAccountID
        self.sourceThreadID = sourceThreadID
        self.capturedAt = capturedAt
        self.provider = provider
        self.account = account
        self.model = model
    }
}
