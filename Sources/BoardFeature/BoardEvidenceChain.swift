import CoreDomain
import Foundation

/// The ten links of an issue's evidence chain in board plan order (§10.1.4).
public enum BoardEvidenceLink: Int, CaseIterable, Sendable {
    case userWording
    case briefing
    case subIssues
    case commits
    case candidate
    case e2eRecording
    case reviewStages
    case merge
    case delivered
    case userConfirmation
}

/// Shown with symbol and word ("belegt", "läuft", "fehlt"), never by colour alone.
public enum BoardEvidenceLinkState: Equatable, Sendable {
    case proven
    case running
    case missing
}

public struct BoardEvidenceChainStep: Equatable, Sendable, Identifiable {
    public var link: BoardEvidenceLink
    public var state: BoardEvidenceLinkState
    /// The proof's own reference where one exists: candidate, E2E candidate or delivered build.
    public var detail: String?

    public var id: BoardEvidenceLink {
        link
    }
}

/// Judges the chain from what the board item and `BoardEvidence` already prove; it adds no proof.
public struct BoardEvidenceChain: Equatable, Sendable {
    public var steps: [BoardEvidenceChainStep]

    /// The first link not yet proven; the detail names its next step.
    public var next: BoardEvidenceChainStep? {
        steps.first { $0.state != .proven }
    }

    /// Columns whose item has a complete briefing (and its sub-issues, written in the same phase).
    static let briefedColumns: Set<BoardColumn> = [
        .bereit, .inArbeit, .abnahme, .umgesetzt, .bittePruefen, .erledigt, .abgenommen,
    ]
    /// Columns in which bound work moves the first open link forward ("Umgesetzt": the journey's acceptance).
    static let activeColumns: Set<BoardColumn> = [.inArbeit, .abnahme, .umgesetzt, .bittePruefen]

    public static func derive(_ entry: BoardOverviewEntry) -> BoardEvidenceChain {
        let item = entry.item
        // "Erledigt" exists only with every proof (§7.2), "Abgenommen" after the journey; both close the chain.
        if item.column.isDone {
            return BoardEvidenceChain(steps: proofs(entry).map {
                BoardEvidenceChainStep(link: $0.link, state: .proven, detail: $0.detail)
            })
        }
        let all = proofs(entry)
        let firstOpen = all.first { !$0.proven }?.link
        let active = item.binding != nil && activeColumns.contains(item.column)
        return BoardEvidenceChain(steps: all.map { proof in
            let state: BoardEvidenceLinkState = if proof.proven {
                .proven
            } else if (active && proof.link == firstOpen)
                || (item.column == .briefing && [.briefing, .subIssues].contains(proof.link)) {
                .running
            } else {
                .missing
            }
            return BoardEvidenceChainStep(link: proof.link, state: state, detail: proof.detail)
        })
    }

    private struct Proof {
        let link: BoardEvidenceLink
        let proven: Bool
        var detail: String?
    }

    private static func proofs(_ entry: BoardOverviewEntry) -> [Proof] {
        let item = entry.item
        let evidence = entry.evidence
            ?? BoardEvidence(currentCandidate: item.candidate, deliveredIn: item.deliveredIn)
        let candidate = evidence.currentCandidate ?? item.candidate
        let delivered = evidence.deliveredIn ?? item.deliveredIn
        let briefed = item.binding != nil || briefedColumns.contains(item.column)
        return [
            Proof(link: .userWording, proven: !item.title.isEmpty),
            Proof(link: .briefing, proven: briefed),
            Proof(link: .subIssues, proven: briefed),
            Proof(link: .commits, proven: candidate != nil || evidence.mergedToRemoteDefault),
            Proof(link: .candidate, proven: candidate != nil, detail: candidate),
            Proof(
                link: .e2eRecording, proven: evidence.hasE2EForCurrentCandidate,
                detail: evidence.hasE2EForCurrentCandidate ? evidence.e2eCandidate : nil,
            ),
            Proof(link: .reviewStages, proven: evidence.requiredStagesProven),
            Proof(link: .merge, proven: evidence.mergedToRemoteDefault),
            Proof(link: .delivered, proven: delivered != nil, detail: delivered),
            Proof(link: .userConfirmation, proven: evidence.userConfirmed),
        ]
    }
}
