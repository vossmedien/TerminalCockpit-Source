import CoreDomain
import Foundation

/// The checks one item needs before the merge, read from its labels (board plan §11). One independent
/// reviewer works through all of them; there is no chain of reviewers.
public enum BoardReviewStage: String, CaseIterable, Sendable {
    case code = "Code/Praxis"
    case design = "Design/UI"
    case security = "Security"
    case performance = "Performance"

    static let labels: [(label: String, stage: BoardReviewStage)] = [
        ("pruefung:design", .design), ("pruefung:security", .security), ("pruefung:performance", .performance),
    ]
}

public enum BoardReviewLabel {
    /// Core-risk items get an explicit boundary check in the review; their full suite runs once at the
    /// end of the work package like every other check (§8.4, user rule 13.11.2026).
    public static let coreRisk = "risiko:kern"
}

/// What the review order is built from. `workerReport` may be present in the intake; it never reaches
/// the order (§7.1).
public struct BoardReviewInput: Equatable, Sendable {
    public var item: BoardItem
    public var userWording: String
    public var briefing: String
    public var evidence: BoardEvidence
    /// Recording, steps and result of the E2E journey on the current candidate.
    public var e2eEvidence: String
    public var workerReport: String?
    public var workerModel: String

    public init(
        item: BoardItem, userWording: String, briefing: String, evidence: BoardEvidence, e2eEvidence: String,
        workerReport: String? = nil, workerModel: String,
    ) {
        self.item = item
        self.userWording = userWording
        self.briefing = briefing
        self.evidence = evidence
        self.e2eEvidence = e2eEvidence
        self.workerReport = workerReport
        self.workerModel = workerModel
    }
}

/// The review order: user wording, briefing, exact candidate and E2E evidence, nothing from the worker.
public struct BoardReviewOrder: Equatable, Sendable {
    public var reference: BoardIssueReference
    public var userWording: String
    public var briefing: String
    public var candidate: String
    public var e2eEvidence: String
    public var stages: [BoardReviewStage]
    public var fullTestRequired: Bool
    /// The worker's identity, kept only to refuse a reviewer that matches it.
    let workerSessionID: String
    let workerModel: String

    /// The text the reviewer receives. Per criterion the reviewer answers passed / failed with
    /// reproduction / not checkable with its limit (§7.1).
    public var text: String {
        let stageText = stages.map(\.rawValue).joined(separator: ", ")
        let coreRisk = fullTestRequired ? " (Kernrisiko: Kerngrenzen prüfen, Volltest im Paket-Endlauf)" : ""
        return """
        Prüfauftrag \(reference.text)
        Kandidat: \(candidate)
        Prüfstufen: \(stageText)\(coreRisk)

        ## Nutzerwortlaut
        \(userWording)

        ## Briefing
        \(briefing)

        ## E2E-Beleg
        \(e2eEvidence)
        """
    }
}

public enum BoardReviewRefusal: Error, Equatable, Sendable {
    case noWorkerBound
    case noCandidate
    case e2eMissingForCandidate(String)
    case sameSessionAsWorker(String)
    case sameModelAsWorker(String)

    /// German reason shown to the lead.
    public var text: String {
        switch self {
        case .noWorkerBound: "Keine gebundene Delegation: Der Worker ist unbekannt, die Unabhängigkeit nicht prüfbar"
        case .noCandidate: "Kein Kandidat: Ohne exakten Kandidaten gibt es keinen Prüfauftrag"
        case let .e2eMissingForCandidate(candidate): "E2E-Beleg zum Kandidaten „\(candidate)“ fehlt"
        case let .sameSessionAsWorker(id): "Prüfer abgelehnt: Session „\(id)“ ist die Session des Workers"
        case let .sameModelAsWorker(model): "Prüfer abgelehnt: Modell „\(model)“ ist das Modell des Workers"
        }
    }
}

public struct BoardReviewer: Equatable, Sendable {
    public var sessionID: String
    public var model: String

    public init(sessionID: String, model: String) {
        self.sessionID = sessionID
        self.model = model
    }
}

public enum BoardReviewAssignment {
    /// The mandatory stages from the labels: code always, the others on their `pruefung:*` label.
    public static func stages(for labels: Set<String>) -> [BoardReviewStage] {
        [.code] + BoardReviewStage.labels.filter { labels.contains($0.label) }.map(\.stage)
    }

    public static func order(from input: BoardReviewInput) throws -> BoardReviewOrder {
        guard let binding = input.item.binding else { throw BoardReviewRefusal.noWorkerBound }
        guard let candidate = input.evidence.currentCandidate, !candidate.isEmpty else {
            throw BoardReviewRefusal.noCandidate
        }
        guard input.evidence.hasE2EForCurrentCandidate else {
            throw BoardReviewRefusal.e2eMissingForCandidate(candidate)
        }
        return BoardReviewOrder(
            reference: input.item.reference, userWording: input.userWording, briefing: input.briefing,
            candidate: candidate, e2eEvidence: input.e2eEvidence, stages: stages(for: input.item.labels),
            fullTestRequired: input.item.labels.contains(BoardReviewLabel.coreRisk),
            workerSessionID: binding.sessionID, workerModel: input.workerModel,
        )
    }

    /// The reviewer must be another session with another model than the worker (§11).
    public static func assign(_ reviewer: BoardReviewer, to order: BoardReviewOrder) throws {
        if reviewer.sessionID == order.workerSessionID {
            throw BoardReviewRefusal.sameSessionAsWorker(reviewer.sessionID)
        }
        if reviewer.model.lowercased() == order.workerModel.lowercased() {
            throw BoardReviewRefusal.sameModelAsWorker(reviewer.model)
        }
    }
}
