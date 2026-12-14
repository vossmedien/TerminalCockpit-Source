import Foundation

/// A push the iPhone shows without anything to answer: a session's task list is done, a worker
/// reported success with steps of its list still open, or a reply was marked as not done or blocked.
/// The Mac removes it after a while.
public struct CompanionMilestone: CompanionItem {
    public static let kind = CompanionItemKind.milestone
    /// How long the record stays in iCloud; the notification itself stays until the user clears it.
    public static let lifetime: TimeInterval = 60 * 60

    public enum Event: String, Codable, Sendable {
        case checklistDone
        /// Also a lead's or worker's reply marked as not done, done otherwise or blocked: iPhones decode
        /// this list closed, and one unknown value dropped all their alerts.
        case openSteps
    }

    public let milestoneID: String
    public let event: Event
    public let sessionID: UUID
    public let project: String
    public let title: String
    public let body: String
    public let at: Date

    public init(
        milestoneID: String, event: Event, sessionID: UUID, project: String, title: String, body: String, at: Date,
    ) {
        self.milestoneID = milestoneID
        self.event = event
        self.sessionID = sessionID
        self.project = project
        self.title = title
        self.body = body
        self.at = at
    }

    public var itemID: String {
        milestoneID
    }
}
