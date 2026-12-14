import Foundation

/// A fast first-instance decision model: answers typed questions about a small state with
/// probabilities and a confidence instead of text. The coordinator and the user stay responsible for
/// uncertain and irreversible decisions; callers fall back to their deterministic behaviour when the
/// service throws.
public protocol DecisionService: Sendable {
    /// Answers all questions of one situation in a single call.
    func decide(state: DecisionState, questions: [DecisionQuestion]) async throws -> DecisionAnswers
}

/// The bounded state sent with a decision: goal, screen tail, last message and optionally the contract.
/// Callers redact secrets before building it; the adapter caps every field again before sending.
public struct DecisionState: Codable, Equatable, Sendable {
    public var goal: String
    public var screenTail: String
    public var lastMessage: String
    public var contract: String?

    public init(goal: String, screenTail: String, lastMessage: String = "", contract: String? = nil) {
        self.goal = goal
        self.screenTail = screenTail
        self.lastMessage = lastMessage
        self.contract = contract
    }
}

public enum DecisionQuestionKind: Equatable, Sendable {
    /// Pick one option; the dictionary maps each option to its description.
    case choice(criteria: [(key: String, description: String)])
    /// An ordered scale from lowest to highest.
    case score(levels: [String])
    /// The probability that the statement in the instructions is true.
    case noul

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.choice(left), .choice(right)):
            left.map(\.key) == right.map(\.key) && left.map(\.description) == right.map(\.description)
        case let (.score(left), .score(right)):
            left == right
        case (.noul, .noul):
            true
        default:
            false
        }
    }
}

public struct DecisionQuestion: Equatable, Sendable {
    public let name: String
    public let instructions: String
    public let kind: DecisionQuestionKind

    public init(name: String, instructions: String, kind: DecisionQuestionKind) {
        self.name = name
        self.instructions = instructions
        self.kind = kind
    }
}

public struct DecisionAnswer: Codable, Equatable, Sendable {
    /// The chosen option for `choice`, the level name for `score`, nil for `noul`.
    public var choice: String?
    /// The probability for `noul`, the probability of the chosen option otherwise.
    public var probability: Double
    /// The sharpness of the distribution; for `noul` the larger of p and 1 − p.
    public var confidence: Double

    public init(choice: String?, probability: Double, confidence: Double) {
        self.choice = choice
        self.probability = probability
        self.confidence = confidence
    }
}

public struct DecisionAnswers: Codable, Equatable, Sendable {
    public var answers: [String: DecisionAnswer]
    public var costUSD: Double
    public var model: String
    public var latency: TimeInterval

    public init(answers: [String: DecisionAnswer], costUSD: Double, model: String, latency: TimeInterval) {
        self.answers = answers
        self.costUSD = costUSD
        self.model = model
        self.latency = latency
    }

    public subscript(name: String) -> DecisionAnswer? {
        answers[name]
    }
}

public enum DecisionServiceError: Error, Equatable, Sendable {
    case disabled
    case missingKey
    case timeout
    case transport(String)
    case invalidResponse(String)
}
