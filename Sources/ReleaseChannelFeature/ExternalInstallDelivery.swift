import Foundation

/// A deliberately narrow state transition for a verified Terminal Cockpit installation made outside an active
/// release lease. The caller verifies the fixed app and repository identity plus Git ancestry first. This type
/// never reads a bundle, path, signature or Git ref itself, so no untrusted path or caller-supplied hash reaches
/// the channel state.
public enum ExternalInstallDelivery {
    public struct Evidence: Equatable, Sendable {
        public let build: Int
        public let revision: String

        public init(build: Int, revision: String) {
            self.build = build
            self.revision = revision
        }
    }

    public enum Relation: Equatable, Sendable {
        case first
        case same
        case newer
        case older
        case unrelated
    }

    public enum Outcome: Equatable, Sendable {
        case recorded(label: String)
        case alreadyRecorded(label: String)
    }

    public enum Failure: LocalizedError, Equatable, Sendable {
        case activeLease
        case openCandidate
        case invalidEvidence
        case olderInstall
        case unrelatedInstall
        case inconsistentState

        public var errorDescription: String? {
            switch self {
            case .activeLease: "Aktive Release-Lease schützt den Kanal."
            case .openCandidate: "Offener Kandidat schützt den Kanal."
            case .invalidEvidence: "Installationsbeleg ist ungültig."
            case .olderInstall: "Installierte Revision ist älter als der Liefernachweis."
            case .unrelatedInstall: "Installierte Revision gehört nicht zur belegten Lieferlinie."
            case .inconsistentState: "Release-Kanal hat keinen prüfbaren Lieferbeleg."
            }
        }
    }

    /// Records only a strictly newer, ancestry-related delivery. Repeating the exact observation has no write.
    /// The one-shot command supplies `relation` only after it read the existing state under the store lock.
    @discardableResult
    public static func record(
        _ state: inout ReleaseChannelState, evidence: Evidence, relation: Relation, now: Date,
    ) throws -> Outcome {
        guard evidence.build > 0, evidence.build < Int.max, isCommit(evidence.revision) else {
            throw Failure.invalidEvidence
        }
        guard state.activeLease(at: now) == nil else { throw Failure.activeLease }
        guard !state.hasOpenCandidate else { throw Failure.openCandidate }

        if relation == .same, let candidate = state.candidate, candidate.phase == .delivered,
           candidate.deliveredRevision == evidence.revision, candidate.label == String(evidence.build) {
            return .alreadyRecorded(label: candidate.label)
        }
        if relation == .first, state.candidate != nil {
            throw Failure.inconsistentState
        }
        guard relation == .first || relation == .newer else {
            throw relation == .older ? Failure.olderInstall : Failure.unrelatedInstall
        }
        if let candidate = state.candidate {
            guard candidate.phase == .delivered else { throw Failure.inconsistentState }
            guard let delivered = candidate.deliveredRevision, isCommit(delivered) else {
                throw Failure.inconsistentState
            }
            if let previousBuild = Int(candidate.label), evidence.build <= previousBuild {
                throw Failure.invalidEvidence
            }
        }

        let label = String(evidence.build)
        state.candidate = deliveredCandidate(evidence, label: label, now: now)
        state.nextCandidateNumber = max(state.nextCandidateNumber, evidence.build + 1)
        state.record(
            "external-install.record",
            actor: "external-install",
            detail: "\(label) @ \(evidence.revision)",
            at: now,
        )
        return .recorded(label: label)
    }

    private static func deliveredCandidate(_ evidence: Evidence, label: String, now: Date) -> ReleaseCandidate {
        var candidate = ReleaseCandidate(
            id: "external-install-\(label)-\(evidence.revision.prefix(12))", label: label,
            branch: "external-install", baseRef: "origin/main", baseCommit: evidence.revision, entryIDs: [],
            createdBy: "external-install", createdAt: now,
        )
        candidate.phase = .delivered
        candidate.contentHead = evidence.revision
        candidate.deliveredRevision = evidence.revision
        candidate.updatedAt = now
        return candidate
    }

    private static func isCommit(_ value: String) -> Bool {
        value.utf8.count == 40 && value.allSatisfy(\.isHexDigit)
    }
}
