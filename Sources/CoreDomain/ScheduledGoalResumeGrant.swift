import CryptoKit
import Foundation

/// Original scheduled authority for resuming an existing Goal, never for creating another Goal.
public struct ScheduledGoalResumeGrant: Codable, Equatable, Sendable {
    public let runID: String
    public let scheduleID: UUID
    public let scheduleRevision: Int
    public let actionIndex: Int
    public let parentRequestID: UUID
    public let historyAccountID: AccountID
    public let backendIdentity: OrchestrationSessionIdentity
    public let originalTokenBudget: Int64?

    public init(
        runID: String, scheduleID: UUID, scheduleRevision: Int, actionIndex: Int,
        parentRequestID: UUID, historyAccountID: AccountID,
        backendIdentity: OrchestrationSessionIdentity, originalTokenBudget: Int64?,
    ) throws {
        self.runID = runID; self.scheduleID = scheduleID; self.scheduleRevision = scheduleRevision
        self.actionIndex = actionIndex; self.parentRequestID = parentRequestID
        self.historyAccountID = historyAccountID; self.backendIdentity = backendIdentity
        self.originalTokenBudget = originalTokenBudget
        try validate()
    }

    public func validate() throws {
        guard !runID.isEmpty, runID.utf8.count <= 1024, !runID.contains(where: { $0.isNewline || $0 == "\0" }),
              scheduleRevision >= 0, actionIndex >= 0, originalTokenBudget.map({ $0 > 0 }) ?? true,
              let thread = backendIdentity.threadID, !thread.isEmpty, thread.utf8.count <= 1024,
              !thread.contains(where: { $0.isNewline || $0 == "\0" }),
              !backendIdentity.runtimeIdentifier.isEmpty, backendIdentity.runtimeIdentifier.utf8.count <= 1024,
              !backendIdentity.runtimeIdentifier.hasPrefix("codex-cli-"),
              !backendIdentity.runtimeIdentifier.localizedCaseInsensitiveContains("unconnected"),
              !backendIdentity.runtimeIdentifier.contains(where: { $0.isWhitespace || $0 == "\0" }) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [],
                debugDescription: "Invalid scheduled Goal resume grant",
            ))
        }
    }

    public var requestID: UUID {
        Self.resumeRequestID(parentRequestID: parentRequestID, actionIndex: actionIndex)
    }

    public static func resumeRequestID(parentRequestID: UUID, actionIndex: Int) -> UUID {
        let slot = "scheduled-orchestrator-action/v1|\(parentRequestID.uuidString)|\(actionIndex)"
        let bytes = Array(SHA256.hash(data: Data(("scheduled-goal-resume/v1|" + slot).utf8)).prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        ))
    }

    private enum CodingKeys: String, CodingKey {
        case runID, scheduleID, scheduleRevision, actionIndex, parentRequestID
        case historyAccountID, backendIdentity, originalTokenBudget
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard values.contains(.originalTokenBudget) else {
            throw DecodingError.keyNotFound(
                CodingKeys.originalTokenBudget,
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "Original budget must be present, including null",
                ),
            )
        }
        try self.init(
            runID: values.decode(String.self, forKey: .runID),
            scheduleID: values.decode(UUID.self, forKey: .scheduleID),
            scheduleRevision: values.decode(Int.self, forKey: .scheduleRevision),
            actionIndex: values.decode(Int.self, forKey: .actionIndex),
            parentRequestID: values.decode(UUID.self, forKey: .parentRequestID),
            historyAccountID: values.decode(AccountID.self, forKey: .historyAccountID),
            backendIdentity: values.decode(OrchestrationSessionIdentity.self, forKey: .backendIdentity),
            originalTokenBudget: values.decodeIfPresent(Int64.self, forKey: .originalTokenBudget),
        )
    }

    public func encode(to encoder: any Encoder) throws {
        try validate()
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(runID, forKey: .runID); try values.encode(scheduleID, forKey: .scheduleID)
        try values.encode(scheduleRevision, forKey: .scheduleRevision); try values.encode(
            actionIndex,
            forKey: .actionIndex,
        )
        try values.encode(parentRequestID, forKey: .parentRequestID)
        try values.encode(historyAccountID, forKey: .historyAccountID)
        try values.encode(backendIdentity, forKey: .backendIdentity)
        try values.encode(originalTokenBudget, forKey: .originalTokenBudget)
    }
}
