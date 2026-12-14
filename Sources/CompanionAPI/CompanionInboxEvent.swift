import CryptoKit
import Foundation

/// Quiet metadata in the state zone. Mail bodies, attachments and instruction payloads stay on the Mac.
public struct CompanionInboxEvent: CompanionItem {
    public static let kind = CompanionItemKind.inbox
    public let eventID: String
    public let eventRevision: Int
    public let dispositionRevision: Int
    public let eventKind: String
    public let status: String
    public let title: String
    public let sourceLabel: String
    public let visibility: String
    public let readAt: Date?
    public let snoozedUntil: Date?
    public let createdAt: Date
    public let updatedAt: Date
    public let sessionID: UUID?
    public let scheduleID: UUID?
    /// Preserves existing local hiding marks while the native question remains open but globally quiet.
    public let questionFingerprint: String?

    public init(
        eventID: String, eventRevision: Int, dispositionRevision: Int,
        eventKind: String, status: String, title: String, sourceLabel: String,
        visibility: String, readAt: Date?, snoozedUntil: Date?, createdAt: Date, updatedAt: Date,
        sessionID: UUID?, scheduleID: UUID?, questionFingerprint: String? = nil,
    ) {
        self.eventID = eventID
        self.eventRevision = eventRevision
        self.dispositionRevision = dispositionRevision
        self.eventKind = eventKind
        self.status = status
        self.title = String(title.prefix(200))
        self.sourceLabel = String(sourceLabel.prefix(120))
        self.visibility = visibility
        self.readAt = readAt
        self.snoozedUntil = snoozedUntil
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.sessionID = sessionID
        self.scheduleID = scheduleID
        self.questionFingerprint = questionFingerprint
    }

    public var itemID: String {
        SHA256.hash(data: Data(eventID.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func suppressesAttention(at now: Date) -> Bool {
        visibility != "normal" || snoozedUntil.map { $0 > now } == true
    }

    /// Reading and visibility never change the source's completion or answer state.
    public func isVisibleUnread(at now: Date) -> Bool {
        readAt == nil && !suppressesAttention(at: now)
    }

    public var isSourceResolved: Bool {
        ["resolved", "superseded", "verified", "completed"].contains(status.lowercased())
    }

    public func requiresAttention(at now: Date) -> Bool {
        ["waiting", "failed", "unknown"].contains(status.lowercased()) && !suppressesAttention(at: now)
    }

    /// The Mac's `Entscheidungen` view: open questions and decisions, failures; receipts excluded.
    public func requiresDecision(at now: Date) -> Bool {
        let status = status.lowercased()
        let open = ["waiting", "failed"].contains(status) || (eventKind == "decision" && status == "working")
        return open && !suppressesAttention(at: now)
    }

    /// The badge counts only what needs a decision, per current event identity.
    public static func openDecisionCount(_ events: [Self], at now: Date) -> Int {
        Set(events.filter { $0.requiresDecision(at: now) }.map(\.eventID)).count
    }

    /// Use the same event identity as the persistent Mac inbox, including when a delivery repeats.
    public static func visibleUnreadCount(_ events: [Self], at now: Date) -> Int {
        let current = Dictionary(events.map { ($0.eventID, $0) }, uniquingKeysWith: { first, next in
            if first.eventRevision != next.eventRevision {
                return first.eventRevision > next.eventRevision ? first : next
            }
            if first.dispositionRevision != next.dispositionRevision {
                return first.dispositionRevision > next.dispositionRevision ? first : next
            }
            return first.updatedAt >= next.updatedAt ? first : next
        })
        return current.values.count { $0.isVisibleUnread(at: now) }
    }
}
