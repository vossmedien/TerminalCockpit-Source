import CoreDomain
import Foundation

enum CockpitNativeQuestionPriority {
    /// Prefer the native reply route for matching inferred prose; distinct questions stay visible.
    static func merge(derived: [CockpitQuestion], native: [CockpitQuestion]) -> [CockpitQuestion] {
        let remaining = derived.filter { question in
            !native.contains { replaces(question, with: $0) }
        }
        var ids = Set<String>()
        return (remaining + native).filter { ids.insert($0.id).inserted }
    }

    static func replaces(_ derived: CockpitQuestion, with native: CockpitQuestion) -> Bool {
        guard derived.sessionID == native.sessionID else { return false }
        if let occurrence = derived.occurrenceID {
            return occurrence == native.occurrenceID
        }
        switch derived.source {
        case .orchestration, .turnEnd, .screenSelection, .hiddenList, .codexInput:
            let text = normalized(native.question)
            return text.count >= 20 && normalized(derived.question).contains(text)
        case .codexApproval, .dialog, .goalWait, .delegation: return false
        }
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
