import Foundation

/// The wake-up input of a settled wait: one machine-readable line, one line for the model. It names
/// IDs and states only, never a note's, report's or task's words.
public enum WaitConditionWake {
    public static let header = "[Cockpit · wait_for]"

    public static func text(
        _ condition: WaitCondition, outcome: WaitCondition.Outcome, state: String, now: Date,
    ) -> String {
        let waited = max(0, Int(now.timeIntervalSince(condition.createdAt) / 60))
        let fields = [
            "id=\(condition.id)", "kind=\(condition.kind.rawValue)", "target=\(token(condition.target))",
            "outcome=\(outcome.rawValue)", "state=\(token(state))", "waited=\(waited)m",
        ]
        return header + " " + fields.joined(separator: " ") + "\n" + sentence(condition, outcome: outcome, state: state)
    }

    private static func sentence(_ condition: WaitCondition, outcome: WaitCondition.Outcome, state: String) -> String {
        let subject = switch condition.kind {
        case .delegation: "Delegation \(condition.target)"
        case .releaseCandidate: "Kandidat \(condition.target)"
        case .note: "Notiz von \(condition.targetName ?? condition.target)"
        }
        guard outcome == .expired else {
            let next = switch condition.kind {
            case .delegation: "Ergebnis: cockpit_delegation_status \(condition.target)."
            case .releaseCandidate: "Stand: cockpit_release_status."
            case .note: "Die Notiz liegt in dieser Session."
            }
            return "Wartebedingung erfüllt: \(subject) ist \(state). \(next)"
        }
        let now = condition.kind == .note ? "\(subject) ist nicht zugestellt" : "\(subject) ist weiter \(state)"
        return "Frist abgelaufen: \(now). Neu entscheiden; nicht erneut warten ohne neue Evidenz."
    }

    /// Keeps the header line one token per field.
    private static func token(_ value: String) -> String {
        value.replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "\n", with: "_")
    }
}
