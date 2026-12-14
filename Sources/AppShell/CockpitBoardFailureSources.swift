import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature

/// The two real sources of AC-O2 failures, read from the bound task's workflow row:
/// 1. a criterion whose assessment of the current contract revision is `failed` (the local check or
///    quality gate result a worker, lead or the assessment sheet recorded with its evidence reference);
/// 2. an independent review package (`kind == .review`) whose submitted result carries the line
///    `Verdict: changesRequested`, the verdict format the review order asks for
///    (`OrchestrationController.createReviewPackage`).
/// Event IDs name the proof (task, criterion and candidate and time; package and result), so a repeat is one event.
enum CockpitBoardFailureSources {
    struct Found: Equatable {
        var event: BoardFailureEvent
        var candidate: String?
    }

    static func found(row: WorkflowTaskProjection, reference: BoardIssueReference) -> [Found] {
        var result: [Found] = []
        for criterion in row.criteria {
            guard let assessment = criterion.assessment, assessment.status == .failed else { continue }
            let id = [
                "check", row.id.rawValue.uuidString, criterion.definition.id, assessment.candidate,
                String(Int(assessment.recordedAt.timeIntervalSince1970)),
            ].joined(separator: "/")
            result.append(Found(
                event: BoardFailureEvent(
                    eventID: id, source: .localCheck, reference: reference,
                    evidenceRef: assessment.evidenceReference,
                    summary: "Kriterium \(criterion.definition.id) nicht erfüllt: "
                        +
                        String((assessment.summary.isEmpty ? criterion.definition.title : assessment.summary)
                            .prefix(240)),
                ),
                candidate: assessment.candidate,
            ))
        }
        for package in row.packages where package.kind == .review && package.status == .resultSubmitted {
            guard let answer = package.resultPackage, let excerpt = answer.answerExcerpt,
                  let finding = reviewerFinding(excerpt) else { continue }
            result.append(Found(
                event: BoardFailureEvent(
                    eventID: "review/\(package.id.rawValue.uuidString)/\(answer.id.uuidString)",
                    source: .reviewer, reference: reference,
                    evidenceRef: "review-package:" + package.id.rawValue.uuidString, summary: finding,
                ),
                candidate: package.reviewCandidate,
            ))
        }
        return result
    }

    /// The text after the verdict line (at most 300 characters) when the reviewer did not pass the candidate.
    static func reviewerFinding(_ excerpt: String) -> String? {
        let pattern = #"(?im)^[^\w\n]{0,4}verdict[^\w\n]{0,4}[ \t]*[:=][ \t]*[^\w\n]{0,4}changesRequested\b[^\w\n]*$"#
        guard let range = excerpt.range(of: pattern, options: .regularExpression) else { return nil }
        let rest = excerpt[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? "Prüfer: Änderungen verlangt." : String(rest.prefix(300))
    }

    /// The lead's own `changesRequested` on this candidate already returned the work and counted the
    /// round, so the board only mirrors the round and never sends a second message.
    static func leadAlreadyReturned(_ handback: LeadHandbackReceipt?, candidate: String?) -> Bool {
        guard let handback, let candidate = candidate?.lowercased() else { return false }
        return handback.decisions.contains {
            $0.outcome == .changesRequested && candidate.contains($0.sourceRevision.prefix(7))
        }
    }
}
