import Foundation

/// A frozen source and a future query have different semantics and UI labels.
public enum ScheduledMailSelection: Codable, Equatable, Sendable {
    case message(MailMessageReference)
    case latest(sourceID: MailSourceID, query: MailQuery)
}
