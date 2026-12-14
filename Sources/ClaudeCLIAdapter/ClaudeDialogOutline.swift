import Foundation

/// The questions of an open `AskUserQuestion` dialog as Claude wrote them into the transcript when
/// it opened the dialog: every step with its header, options and their descriptions. Which step
/// the terminal shows is read from the screen; this only names and explains the steps.
public struct ClaudeDialogOutline: Equatable, Sendable {
    public struct Option: Equatable, Sendable {
        public let label: String
        public let description: String?

        public init(label: String, description: String? = nil) {
            self.label = label
            self.description = description
        }
    }

    public struct Step: Equatable, Sendable {
        /// The short name on the dialog's tab bar ("Domain").
        public let header: String?
        public let question: String
        public let options: [Option]
        public let multiSelect: Bool

        public init(header: String?, question: String, options: [Option], multiSelect: Bool) {
            self.header = header
            self.question = question
            self.options = options
            self.multiSelect = multiSelect
        }
    }

    public let steps: [Step]

    public init(steps: [Step]) {
        self.steps = steps
    }

    /// The tool input's `questions`; nil without a question.
    static func parse(_ input: [String: Any]?) -> Self? {
        let steps = (input?["questions"] as? [[String: Any]] ?? []).compactMap { question -> Step? in
            guard let text = question["question"] as? String else { return nil }
            let options = (question["options"] as? [[String: Any]] ?? []).compactMap { option -> Option? in
                guard let label = option["label"] as? String else { return nil }
                let description = (option["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return Option(label: label, description: description?.isEmpty == false ? description : nil)
            }
            let header = (question["header"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let multiSelect = question["multiSelect"] as? Bool ?? false
            return Step(header: header, question: text, options: options, multiSelect: multiSelect)
        }
        return steps.isEmpty ? nil : Self(steps: steps)
    }
}
