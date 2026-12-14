import CoreDomain
import Foundation

/// A durable source pointer. It does not include content and can be bound to a work package safely.
public struct MailMessageReference: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let sourceID: MailSourceID
    public let accountID: String
    public let mailboxID: String
    public let internetMessageID: String?

    public init(id: String, sourceID: MailSourceID, accountID: String, mailboxID: String, internetMessageID: String?) {
        self.id = id
        self.sourceID = sourceID
        self.accountID = accountID
        self.mailboxID = mailboxID
        self.internetMessageID = internetMessageID
    }
}

public enum MailAttachmentAvailability: String, Codable, Equatable, Hashable, Sendable {
    case available
    case notDownloaded
    case unknown
}

/// Distinguishes an intentionally metadata-only search result from an unavailable message body.
public enum MailContentAvailability: String, Codable, Equatable, Hashable, Sendable {
    case metadataOnly
    case available
    case unavailable
}

public struct MailAttachment: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let mimeType: String?
    public let byteCount: Int?
    public let availability: MailAttachmentAvailability

    public init(
        id: String,
        name: String,
        mimeType: String?,
        byteCount: Int?,
        availability: MailAttachmentAvailability,
    ) {
        self.id = id
        self.name = name
        self.mimeType = mimeType
        self.byteCount = byteCount
        self.availability = availability
    }
}

/// Bounded read-only content. The original message remains in the selected mail program unchanged.
public struct MailMessageSnapshot: Codable, Equatable, Sendable {
    public static let maximumBodyCharacters = 32000
    public let reference: MailMessageReference
    public let sender: String
    public let subject: String
    public let receivedAt: Date?
    public let headers: [String: String]
    public let body: String?
    public let contentAvailability: MailContentAvailability
    public let bodyIsTruncated: Bool
    public let attachments: [MailAttachment]
    public let observedAt: Date

    public init(
        reference: MailMessageReference, sender: String, subject: String, receivedAt: Date?,
        headers: [String: String], body: String?, contentAvailability: MailContentAvailability,
        bodyIsTruncated: Bool,
        attachments: [MailAttachment], observedAt: Date,
    ) {
        self.reference = reference
        self.sender = sender
        self.subject = subject
        self.receivedAt = receivedAt
        self.headers = headers
        self.body = body.map { String($0.prefix(Self.maximumBodyCharacters)) }
        self.contentAvailability = contentAvailability
        self.bodyIsTruncated = bodyIsTruncated || (body?.count ?? 0) > Self.maximumBodyCharacters
        self.attachments = attachments
        self.observedAt = observedAt
    }
}

/// Metadata predicates are ANDed. Empty fields deliberately mean no predicate.
public struct MailQuery: Codable, Equatable, Sendable {
    public static let maximumResultCount = 100
    public let sender: String?
    public let accountID: String?
    public let mailboxID: String?
    public let subject: String?
    public let receivedAfter: Date?
    public let receivedBefore: Date?
    public let resultLimit: Int

    public init(
        sender: String? = nil, accountID: String? = nil, mailboxID: String? = nil, subject: String? = nil,
        receivedAfter: Date? = nil, receivedBefore: Date? = nil, resultLimit: Int = 20,
    ) {
        self.sender = Self.term(sender)
        self.accountID = Self.term(accountID)
        self.mailboxID = Self.term(mailboxID)
        self.subject = Self.term(subject)
        self.receivedAfter = receivedAfter
        self.receivedBefore = receivedBefore
        self.resultLimit = min(max(1, resultLimit), Self.maximumResultCount)
    }

    private static func term(_ value: String?) -> String? {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
