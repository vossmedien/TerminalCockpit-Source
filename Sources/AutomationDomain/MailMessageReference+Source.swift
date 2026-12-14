import Foundation

public extension MailMessageReference {
    /// Encode all parts, including mailbox delimiters, so equal numeric IDs from different stores cannot collide.
    var sourceReference: String {
        let parts = [sourceID.rawValue, accountID, mailboxID, id]
        return "cockpit-mail:" + parts.map { Data($0.utf8).base64EncodedString() }.joined(separator: ".")
    }
}
