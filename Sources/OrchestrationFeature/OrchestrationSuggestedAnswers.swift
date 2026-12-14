import CoreDomain
import Foundation

/// Answers the coordinator suggests for a session's open question that names no options of its own,
/// offered to the user as buttons marked as a suggestion. Only an assessment that read the session
/// while the question stood suggests them: a question no round assessed gets no buttons.
public struct OrchestrationSuggestedAnswers: Equatable, Sendable {
    public static let count = 2 ... 4
    public static let maximumLength = 80

    public let options: [String]
    /// When the round that suggested them began reading the session.
    public let readAt: Date
    /// The question the coordinator itself escalated to the user in that round, in its stored words.
    public let escalatedQuestion: String?

    /// Nil unless two to four distinct, non-empty options remain; longer ones are cut for a button.
    public init?(_ proposed: [String]?, readAt: Date, escalatedQuestion: String? = nil) {
        var seen = Set<String>()
        let options = (proposed ?? []).compactMap { option -> String? in
            let line = option.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, seen.insert(line.lowercased()).inserted else { return nil }
            return line.count > Self.maximumLength ? String(line.prefix(Self.maximumLength - 1)) + "…" : line
        }
        guard Self.count.contains(options.count) else { return nil }
        self.options = options
        self.readAt = readAt
        self.escalatedQuestion = escalatedQuestion
    }

    /// The options for a question that began at `askedAt`: the escalated question by its words, any
    /// other only when the round read the session after it began. Unknown beginnings get none.
    public func options(for question: String, askedAt: Date?) -> [String] {
        if let escalatedQuestion, escalatedQuestion == question {
            return options
        }
        guard let askedAt, askedAt <= readAt else { return [] }
        return options
    }
}

extension OrchestrationController {
    /// Each assessed session's suggestions replace the previous round's; a finding without any clears them.
    func recordSuggestedAnswers(_ finding: OrchestrationFinding, sessionID: SessionID?, escalated: String?) {
        guard let sessionID else { return }
        suggestedAnswers[sessionID] = OrchestrationSuggestedAnswers(
            finding.suggestedOptions, readAt: userAnswers.roundStartedAt ?? .distantPast, escalatedQuestion: escalated,
        )
    }
}
