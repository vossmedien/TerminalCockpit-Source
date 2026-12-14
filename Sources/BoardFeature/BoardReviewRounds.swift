import CoreDomain
import Foundation

/// The `Komplexität` label values (board plan §6.2).
public enum BoardComplexity: String, Equatable, Sendable {
    case einfach, mittel, schwer

    /// One level up (§7.5); `schwer` stays, it already goes to a strong model or the lead.
    public var raised: BoardComplexity {
        switch self {
        case .einfach: .mittel
        case .mittel, .schwer: .schwer
        }
    }

    /// Jev's input for the worker (§6.2): einfach → cheap, mittel → standard, schwer → strong. The
    /// class routes without an assessor turn, so a start under the launch hold needs no orchestrator.
    public var taskClass: DelegationTaskClass {
        switch self {
        case .einfach: .mechanical
        case .mittel: .routine
        case .schwer: .demanding
        }
    }

    /// An item without the field (or with an unknown value) counts as `mittel`.
    public static func taskClass(of item: BoardItem) -> DelegationTaskClass {
        (item.complexity.flatMap(BoardComplexity.init(rawValue:)) ?? .mittel).taskClass
    }
}

public enum BoardReviewDecision: Equatable, Sendable {
    case anotherRound(remaining: Int)
    /// Two rounds failed: lead or stronger model takes over; the same worker gets no third round.
    case escalate(complexity: BoardComplexity?)

    public var allowsSameWorker: Bool {
        if case .anotherRound = self {
            return true
        }
        return false
    }

    public var comment: String? {
        guard case let .escalate(complexity) = self else { return nil }
        let level = complexity.map { " Komplexität: \($0.rawValue)." } ?? ""
        return "Nach \(AcceptanceBudget.maximumCorrectionRounds) gescheiterten Prüfrunden geht das Issue an den Lead "
            + "oder ein stärkeres Modell; keine dritte Runde mit demselben Worker." + level
    }
}

/// Board plan §7.5 / AC-8. The count is the delegation's acceptance budget (ADR 0048), passed in as
/// `BoardEvidence.correctionRounds` or `BoardItem.reviewRound`; this type keeps no count of its own.
public enum BoardReviewRounds {
    public static func decide(correctionRounds: Int, complexity: BoardComplexity? = nil) -> BoardReviewDecision {
        let budget = AcceptanceBudget(correctionRounds: correctionRounds)
        guard budget.refusal() != nil else { return .anotherRound(remaining: budget.remainingRounds) }
        return .escalate(complexity: complexity?.raised)
    }

    public static func decide(evidence: BoardEvidence, complexity: BoardComplexity? = nil) -> BoardReviewDecision {
        decide(correctionRounds: evidence.correctionRounds, complexity: complexity)
    }
}
