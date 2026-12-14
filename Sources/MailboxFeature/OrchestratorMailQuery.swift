import Foundation

/// A single foreground read; no mailbox index or mutation capability.
public struct OrchestratorMailQuery: Codable, Equatable, Sendable {
    public static let allowedAccounts = ["Example Studio", "Example Agency"]
    public let account: String?
    public let mailbox: String?
    public let sender: String?
    public let subject: String?
    public let receivedAfter: TimeInterval
    public let receivedBefore: TimeInterval
    public let limit: Int
    public let excerptCharacters: Int

    public init(
        account: String?, mailbox: String?, sender: String?, subject: String?,
        receivedAfter: TimeInterval?, receivedBefore: TimeInterval?, limit: Int?, now: Date = Date(),
    ) throws {
        if let account, !Self.allowedAccounts.contains(account) {
            throw MailboxReadError.unsupportedAccount
        }
        let before = receivedBefore ?? now.timeIntervalSince1970
        let after = receivedAfter ?? before - 7 * 86400
        guard before.isFinite, after.isFinite, after <= before,
              (1 ... 20).contains(limit ?? 10),
              [mailbox, sender, subject].allSatisfy({ ($0?.count ?? 0) <= 200 })
        else { throw MailboxReadError.malformedResponse }
        self.account = account
        self.mailbox = mailbox
        self.sender = sender
        self.subject = subject
        self.receivedAfter = after
        self.receivedBefore = before
        self.limit = limit ?? 10
        excerptCharacters = 500
    }
}
