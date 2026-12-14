import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// Reference to the app-validated original note, retained in the existing resume inbox.
/// This is not a grant by itself: the consumer revalidates the original note and native receipt.
public struct OwnerHandbackGoalResume: Codable, Equatable, Sendable {
    public let noteID: String
    public let noteAcceptedAt: Date
    public let payloadDigest: String
    public let authority: String
    public let historyAccountID: AccountID
    public let originalTokenBudget: Int64?

    public init(
        noteID: String, noteAcceptedAt: Date, payloadDigest: String, authority: String,
        historyAccountID: AccountID, originalTokenBudget: Int64?,
    ) {
        self.noteID = noteID; self.noteAcceptedAt = noteAcceptedAt; self.payloadDigest = payloadDigest
        self.authority = authority
        self.historyAccountID = historyAccountID; self.originalTokenBudget = originalTokenBudget
    }

    private enum CodingKeys: String, CodingKey {
        case noteID, noteAcceptedAt, payloadDigest, authority, historyAccountID, originalTokenBudget
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard values.contains(.originalTokenBudget) else {
            throw DecodingError.keyNotFound(
                CodingKeys.originalTokenBudget,
                .init(codingPath: decoder.codingPath, debugDescription: "Original budget missing, including null"),
            )
        }
        try self.init(
            noteID: values.decode(String.self, forKey: .noteID),
            noteAcceptedAt: values.decode(Date.self, forKey: .noteAcceptedAt),
            payloadDigest: values.decode(String.self, forKey: .payloadDigest),
            authority: values.decode(String.self, forKey: .authority),
            historyAccountID: values.decode(AccountID.self, forKey: .historyAccountID),
            originalTokenBudget: values.decodeIfPresent(Int64.self, forKey: .originalTokenBudget),
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(noteID, forKey: .noteID); try values.encode(noteAcceptedAt, forKey: .noteAcceptedAt)
        try values.encode(payloadDigest, forKey: .payloadDigest); try values.encode(authority, forKey: .authority)
        try values.encode(historyAccountID, forKey: .historyAccountID)
        try values.encode(originalTokenBudget, forKey: .originalTokenBudget)
    }
}

public extension SessionReopenRequest {
    func bindingOwnerHandback(_ handback: OwnerHandbackGoalResume) throws -> Self {
        guard caller?.isManaged == true, delegationID != nil, scheduledGoalResume == nil,
              resumeGoalCreatedAt != nil, resumeGoalObjectiveSHA256 != nil,
              repairDirectory == nil, !releaseSessionLatch, id == handback.noteID,
              handback.noteAcceptedAt.timeIntervalSince1970.isFinite,
              !handback.authority.isEmpty, handback.authority.utf8.count <= 32768,
              handback.payloadDigest.count == 64,
              handback.payloadDigest.allSatisfy({ "0123456789abcdef".contains($0) }),
              handback.originalTokenBudget.map({ $0 > 0 }) ?? true,
              ownerHandback == nil || ownerHandback == handback else {
            throw SessionReopenInboxError.invalid("owner_handback")
        }
        var request = self; request.ownerHandback = handback
        return request
    }
}
