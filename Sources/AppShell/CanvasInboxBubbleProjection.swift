import CoreDomain
import Foundation

/// A minimal, non-persistent inbox representation for a transient canvas bubble.
struct CanvasInboxBubbleCandidate: Equatable, Identifiable, Sendable {
    let id: String
    let projectID: ProjectID?
    let sessionID: SessionID?
    let createdAt: Date
    let title: String
    let preview: String
    var updatedAt: Date?
    /// The inbox event's kind (`InboxEvent.Kind`), so the live stream knows a question or a failure.
    var kind: String?
    /// The event was resolved or superseded since; the live stream marks it settled.
    var isSettled = false
}
