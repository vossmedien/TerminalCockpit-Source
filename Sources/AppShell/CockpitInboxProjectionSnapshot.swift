import AutomationDomain
import CoreDomain
import CryptoKit
import Foundation

/// One exact live question occurrence. The root supplies identities from the current session source.
struct CockpitInboxQuestionOccurrence: Equatable {
    let provider: String
    let occurrenceID: String
    let accountID: AccountID?
    let projectID: ProjectID?
    let sessionID: SessionID
    let threadID: String?
    let taskID: OrchestrationTaskID?
    let questionID: String?
    let dialogKey: String?
    let sourceLabel: String
    let text: String
    let askedAt: Date
}

struct CockpitInboxSessionBinding: Equatable {
    let accountID: AccountID
    let threadID: String?
}

/// Bounded root input. Disappearance from this snapshot never asserts that a source was answered.
struct CockpitInboxProjectionSnapshot: Equatable {
    static let maximumQuestions = 100
    static let maximumReceipts = 200

    let questions: [CockpitInboxQuestionOccurrence]
    let orchestration: OrchestrationState?
    let instructionReceipts: [NativeInstructionReceipt]
    let resolvedQuestions: [CockpitInboxQuestionResolution]
    let completions: [InboxEvent]
    let historicalAsyncReviews: [CockpitAsyncQuestionReview]
    /// The open tiles' sessions; `nil` when unknown, so absence retires nothing.
    let sessionBindings: [SessionID: CockpitInboxSessionBinding]?

    var unresolvedQuestions: [CockpitInboxQuestionOccurrence] {
        questions.filter { question in
            !resolvedQuestions.contains {
                $0.sessionID == question.sessionID && $0.accountID == question.accountID
                    && $0.threadID == question.threadID && $0.occurrenceID == question.occurrenceID
                    && ($0.issuedAt.map { abs(question.askedAt.timeIntervalSince($0)) < 0.001 } ?? true)
            }
        }
    }

    init(
        questions: [CockpitInboxQuestionOccurrence], orchestration: OrchestrationState?,
        instructionReceipts: [NativeInstructionReceipt],
        resolvedQuestions: [CockpitInboxQuestionResolution] = [],
        completions: [InboxEvent] = [],
        historicalAsyncReviews: [CockpitAsyncQuestionReview] = [],
        sessionBindings: [SessionID: CockpitInboxSessionBinding]? = nil,
    ) {
        self.questions = Array(questions.prefix(Self.maximumQuestions))
        self.orchestration = orchestration
        self.instructionReceipts = Array(instructionReceipts.prefix(Self.maximumReceipts))
        self.resolvedQuestions = Array(resolvedQuestions.prefix(Self.maximumReceipts))
        self.completions = Array(completions.suffix(Self.maximumReceipts))
        self.historicalAsyncReviews = Array(historicalAsyncReviews.prefix(Self.maximumQuestions))
        self.sessionBindings = sessionBindings
    }
}

struct CockpitInboxQuestionResolution: Equatable, Sendable {
    let sessionID: SessionID
    let accountID: AccountID
    let threadID: String
    let occurrenceID: String
    var historyAccountID: AccountID?
    var projectID: ProjectID?
    var isLiveAsync = false
    var isAnswered = true
    /// A screen-dialog closure is valid only for the original occurrence's issue time.
    var issuedAt: Date?
}

/// Stored in the existing source metadata, never interpreted as reply or steering authority.
struct CockpitInboxAsyncReviewBinding: Codable, Equatable {
    let namespace: String
    let projectID: ProjectID
    let sessionID: SessionID
    let accountID: AccountID
    let historyAccountID: AccountID
    let threadID: String
    let originatingTurnID: String
    let toolCallID: String
    let occurrenceID: String
    let questionIndex: Int
    let issuedAt: Date?
    let capturedAt: Date
    var exactNativeReplyReferenceObserved: Bool = false

    init(_ review: CockpitAsyncQuestionReview) {
        namespace = "codex-async-review/v1"
        projectID = review.projectID; sessionID = review.sessionID
        accountID = review.accountID; historyAccountID = review.historyAccountID
        threadID = review.occurrence.threadID; originatingTurnID = review.occurrence.originatingTurnID
        toolCallID = review.occurrence.toolCallID; occurrenceID = review.occurrence.occurrenceID
        questionIndex = review.occurrence.questionIndex; issuedAt = review.occurrence.issuedAt
        capturedAt = review.occurrence.capturedAt
    }

    var eventID: String {
        let fields = [
            namespace,
            projectID.rawValue.uuidString,
            sessionID.rawValue.uuidString,
            accountID.rawValue.uuidString,
            historyAccountID.rawValue.uuidString,
            threadID,
            originatingTurnID,
            toolCallID,
            occurrenceID,
            String(questionIndex),
        ]
        let canonical = fields.map { "\($0.utf8.count):" + $0 }.joined()
        return "async-review|" + SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    var sourceKey: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func read(_ event: InboxEvent) -> Self? {
        guard let key = event.source.dialogKey, let data = key.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        guard let value = try? decoder.decode(Self.self, from: data), value.namespace == "codex-async-review/v1",
              event.id == value.eventID, event.kind == .summary,
              event.source.projectID == value.projectID, event.source.sessionID == value.sessionID,
              event.source.accountID == value.accountID, event.source.threadID == value.threadID,
              event.source.questionID == value.occurrenceID else { return nil }
        return value
    }

    func matches(_ resolution: CockpitInboxQuestionResolution) -> Bool {
        resolution.sessionID == sessionID && resolution.accountID == accountID
            && resolution.historyAccountID == historyAccountID && resolution.threadID == threadID
            && resolution.occurrenceID == occurrenceID && resolution.projectID == projectID
    }
}
