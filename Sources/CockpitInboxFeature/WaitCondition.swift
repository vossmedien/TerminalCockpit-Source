import Foundation
import SessionInsightFeature

/// A durable wait a managed session registers with `cockpit_wait_for` instead of polling
/// (`docs/adr/0068-cockpit-wait-for.md`). The helper writes it; the app settles it exactly once,
/// when its target is reached or its deadline passes, and wakes the waiting session with one input.
public struct WaitCondition: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        /// A delegation's receipt reaches an end state (`delegationEndStates`).
        case delegation
        /// The repository's release candidate with this label is delivered, rejected or superseded.
        case releaseCandidate = "release_candidate"
        /// A note from this session reaches the waiting session; the note itself is the wake-up.
        case note
    }

    public enum Outcome: String, Codable, Sendable {
        case satisfied
        case expired
        /// The waiting tile is gone; nothing is delivered.
        case waiterGone = "waiter_gone"
        case cancelled
    }

    public static let minimumTimeoutMinutes = 1
    /// One day: a longer wait is a plan, not a wait, and belongs in a schedule.
    public static let maximumTimeoutMinutes = 1440
    public static let maximumOpenPerSession = 8
    /// Settled records stay this long for reading back, then the app removes them.
    public static let retention: TimeInterval = 7 * 24 * 3600
    /// A wake-up the waiter cannot take (tile stopped, project paused) is retried this long past the
    /// deadline; then the wait settles as `waiter_gone` without one.
    public static let undeliverableGrace: TimeInterval = 24 * 3600
    /// The receipt states after which a delegation makes no further progress on its own.
    public static let delegationEndStates: Set<ExternalDelegationReceipt.State> = [
        .reported, .forwarded, .declined, .ended, .unknown, .failedStart,
    ]

    public let id: String
    /// The caller's idempotency key: the same key from the same session returns the same wait.
    public let requestID: String?
    public let kind: Kind
    /// Delegation ID, candidate label, or the note sender's full session ID.
    public let target: String
    /// The target as the caller wrote it; a repeated `request_id` must name it again.
    public let requestedTarget: String?
    /// The note sender's display name, for the wake text only.
    public let targetName: String?
    public let waiterSessionID: String
    public let waiterProjectID: String
    public let workingDirectory: String
    public let createdAt: Date
    public let deadline: Date
    public var outcome: Outcome?
    /// The target's state the app observed when it settled the wait.
    public var observedState: String?
    public var settledAt: Date?

    public init(
        id: String = WaitCondition.newID(), requestID: String?, kind: Kind, target: String,
        requestedTarget: String? = nil, targetName: String? = nil,
        waiterSessionID: String, waiterProjectID: String, workingDirectory: String, createdAt: Date,
        timeoutMinutes: Int,
    ) {
        self.id = id
        self.requestID = requestID
        self.kind = kind
        self.target = target
        self.requestedTarget = requestedTarget
        self.targetName = targetName
        self.waiterSessionID = waiterSessionID.lowercased()
        self.waiterProjectID = waiterProjectID
        self.workingDirectory = workingDirectory
        self.createdAt = createdAt
        deadline = createdAt.addingTimeInterval(TimeInterval(timeoutMinutes) * 60)
    }

    public var isOpen: Bool {
        outcome == nil
    }

    public static func newID() -> String {
        "w-" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    }

    public static func isValidID(_ id: String) -> Bool {
        id.utf8.count == 10 && id.hasPrefix("w-") && id.dropFirst(2).allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    public static func isValidTimeout(_ minutes: Int) -> Bool {
        (minimumTimeoutMinutes ... maximumTimeoutMinutes).contains(minutes)
    }
}

public extension WaitCondition {
    /// The note sender a waiting session names: one session of its project (or another project's
    /// lead, as `cockpit_note` allows), never itself.
    static func noteSender(
        _ reference: String, waiter: SessionInsightEntry, among entries: [SessionInsightEntry],
    ) -> SessionInsightEntry? {
        guard let sender = try? SessionNoteRules.find(reference, among: entries, preferring: waiter.projectID),
              sender.id.lowercased() != waiter.id.lowercased(),
              sender.projectID == waiter.projectID || SessionNoteRules.isLeadToLead(sender: sender, target: waiter)
        else { return nil }
        return sender
    }
}
