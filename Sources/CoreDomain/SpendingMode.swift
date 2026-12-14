import Foundation

/// The user's two operating modes (ADR 0057). Missing in older settings means `everyday`: the mode is
/// absent by default and nothing changes until the user switches it on. Only the user sets it.
public enum SpendingMode: String, Codable, CaseIterable, Equatable, Sendable {
    case everyday
    case saving
}

/// One-off user approval for a request above the saving profile (D4): the lead may not make work
/// quietly more expensive, so a single approved run is recorded, named in the receipt and consumed.
/// The approval is reserved for the delegation and project that first used it, so a planning check
/// does not burn it before the effect and no parallel start can take it (D4).
public struct SpendingEscalationGrant: Codable, Equatable, Sendable {
    /// Why the user allowed exactly one more expensive run.
    public var reason: String
    public var grantedAt: Date
    /// The delegation the grant is reserved for and consumed by; nil while it is still free.
    public var usedBy: String?
    /// When that delegation first applied the grant (planning); the reservation, not a consumption.
    public var usedAt: Date?
    /// The project the reservation belongs to, so another project cannot use it.
    public var projectID: String?
    /// Set once the effect really started with the grant; nil while only reserved.
    public var consumedAt: Date?

    public init(
        reason: String, grantedAt: Date = Date(), usedBy: String? = nil, usedAt: Date? = nil,
        projectID: String? = nil, consumedAt: Date? = nil,
    ) {
        self.reason = reason
        self.grantedAt = grantedAt
        self.usedBy = usedBy
        self.usedAt = usedAt
        self.projectID = projectID
        self.consumedAt = consumedAt
    }

    /// Never used and never consumed: any single delegation may reserve it.
    public var isAvailable: Bool {
        usedBy == nil && consumedAt == nil
    }

    /// True while this delegation may still start with the grant: an unused grant, or the reservation
    /// this very delegation made. Another delegation or project never gets it (no parallel start), and
    /// a consumed grant serves nobody: the approval is for exactly one run (review 5, point 5).
    public func permits(delegation: String?, projectID: String?) -> Bool {
        guard consumedAt == nil else { return false }
        guard let usedBy else { return true }
        guard let delegation, usedBy == delegation else { return false }
        guard let projectID, let reservedProject = self.projectID else { return true }
        return reservedProject.caseInsensitiveCompare(projectID) == .orderedSame
    }

    /// Reserves the grant for one delegation and project at the planning check.
    public mutating func reserve(delegation: String, projectID: String?, at date: Date = Date()) {
        guard usedBy == nil else { return }
        usedBy = delegation
        usedAt = date
        self.projectID = projectID
    }

    /// Marks the reserved grant as really used once the effect started.
    public mutating func consume(at date: Date = Date()) {
        consumedAt = date
    }
}
