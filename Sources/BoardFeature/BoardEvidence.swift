import CoreDomain
import Foundation

/// What the cockpit has machine-proven about one item's work. The caller reads it from the existing
/// sources (workflow contract, Git, delivery receipt, acceptance budget) by the item's binding; this
/// module only judges it.
public struct BoardEvidence: Equatable, Sendable {
    /// The candidate the work is judged on now; a correction replaces it.
    public var currentCandidate: String?
    /// The candidate the attached E2E evidence was recorded on.
    public var e2eCandidate: String?
    /// Bound candidate proven by Git to be part of the ticket verdict's revision. Read-only dashboard hint.
    public var includedBoundCandidate: String?
    /// The linked commit is an ancestor of the default branch on the remote.
    public var mergedToRemoteDefault: Bool
    /// The delivered build or live revision whose SHA has the commit as ancestor; nil until proven.
    public var deliveredIn: String?
    /// Start of the review period: delivery, or later the moment the item was first seen in "Bitte prüfen".
    public var deliveredAt: Date?
    /// The required stages of ADR 0048 are proven for the current revision.
    public var requiredStagesProven: Bool
    public var userConfirmed: Bool
    /// Correction rounds of the bound delegation, as its acceptance budget counts them.
    public var correctionRounds: Int
    /// The issue body the briefing is judged on (§6.1); nil counts as an empty briefing.
    public var briefingBody: String?
    /// TC#364: the accepted work declares the ticket done (`BoardTicketCompletion`), not one part of it. Only then
    /// may proven, merged work leave "In Arbeit"/"Abnahme"; else it is a part that leaves a progress comment.
    public var completesTicket: Bool
    /// TC#388: the lead's newest decision on the current commit is `accepted` without a line that reports a visible
    /// check („E2E:“, „Sichtbeleg:“, „Sichtprüfung:“); `BoardJourneyPending` marks the ticket.
    public var acceptedWithoutVisibleCheck = false

    public init(
        currentCandidate: String? = nil, e2eCandidate: String? = nil, mergedToRemoteDefault: Bool = false,
        deliveredIn: String? = nil, deliveredAt: Date? = nil, requiredStagesProven: Bool = false,
        userConfirmed: Bool = false, correctionRounds: Int = 0,
        briefingBody: String? = nil, completesTicket: Bool = false,
    ) {
        self.briefingBody = briefingBody
        self.completesTicket = completesTicket
        self.currentCandidate = currentCandidate
        self.e2eCandidate = e2eCandidate
        self.mergedToRemoteDefault = mergedToRemoteDefault
        self.deliveredIn = deliveredIn
        self.deliveredAt = deliveredAt
        self.requiredStagesProven = requiredStagesProven
        self.userConfirmed = userConfirmed
        self.correctionRounds = correctionRounds
    }

    /// The E2E gate: evidence exists and belongs to exactly the current candidate.
    public var hasE2EForCurrentCandidate: Bool {
        guard let currentCandidate, !currentCandidate.isEmpty else { return false }
        return e2eCandidate == currentCandidate
    }
}

/// One missing proof, named in the reset comment. Carries no issue content (privacy rule).
public enum BoardEvidenceGap: Equatable, Sendable {
    case noDelegationBound
    case e2eMissing(candidate: String?)
    case notMergedToRemoteDefault
    case notInDeliveredArtifact
    case requiredStagesMissing
    case awaitingUserConfirmation(until: Date?)

    public var text: String {
        switch self {
        case .noDelegationBound:
            "Keine gebundene Delegation (In Arbeit setzt nur der Start im Cockpit)"
        case let .e2eMissing(candidate):
            "E2E-Beleg zum aktuellen Kandidaten fehlt" + (candidate.map { " (\($0))" } ?? " (kein Kandidat)")
        case .notMergedToRemoteDefault:
            "Commit ist nicht auf dem Default-Branch des Remotes"
        case .notInDeliveredArtifact:
            "Commit ist im gelieferten Build bzw. in der Live-Revision nicht nachgewiesen"
        case .requiredStagesMissing:
            "Pflichtstufen (ADR 0048) für die aktuelle Revision nicht belegt"
        case let .awaitingUserConfirmation(until):
            "Nutzerbestätigung fehlt" + (until.map { ", Prüffrist bis \($0.formatted(.iso8601))" } ?? "")
        }
    }
}
