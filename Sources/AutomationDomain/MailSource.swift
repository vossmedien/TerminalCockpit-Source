import CoreDomain
import Foundation

/// A configured mail program. Credentials and app-specific database paths never enter this value.
public struct MailSourceID: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String

    public init?(rawValue: String) {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 160 else { return nil }
        self.rawValue = value
    }

    private init(canonicalValue: String) {
        rawValue = canonicalValue
    }

    public static let appleMail = MailSourceID(canonicalValue: "apple-mail")
}

/// A mail program the Cockpit can name and select. Availability remains an adapter concern.
public struct MailProgramDescriptor: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: MailSourceID
    public let displayName: String
    public let bundleIdentifier: String

    public init(id: MailSourceID, displayName: String, bundleIdentifier: String) {
        self.id = id
        self.displayName = displayName
        self.bundleIdentifier = bundleIdentifier
    }

    public static let appleMail = Self(
        id: .appleMail, displayName: "Apple Mail", bundleIdentifier: "com.apple.mail",
    )
}

/// An account as exposed by the selected mail program, without addresses or authentication data.
public struct MailAccount: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// A mailbox path is retained because Apple Mail permits nested archive folders with duplicate names.
public struct Mailbox: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let accountID: String
    public let name: String
    public let path: [String]

    public init(id: String, accountID: String, name: String, path: [String]) {
        self.id = id
        self.accountID = accountID
        self.name = name
        self.path = path
    }
}

/// Discovery result captured at one instant; an empty list is a valid readable program state.
public struct MailSourceCatalog: Codable, Equatable, Sendable {
    public let source: MailProgramDescriptor
    public let accounts: [MailAccount]
    public let mailboxes: [Mailbox]
    public let observedAt: Date

    public init(source: MailProgramDescriptor, accounts: [MailAccount], mailboxes: [Mailbox], observedAt: Date) {
        self.source = source
        self.accounts = accounts
        self.mailboxes = mailboxes
        self.observedAt = observedAt
    }
}
