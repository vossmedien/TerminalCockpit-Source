import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// The consumer authorizes this exact source, destination and caller before any native effect.
public struct SessionProjectMoveControlRequest: Codable, Equatable, Sendable, Identifiable {
    public let move: SessionProjectMoveRequest
    /// Nil is the local operator; an external identity never grants managed-session authority.
    public let caller: OrchestratorMessageCaller?
    public let createdAt: Date
    public var id: String {
        move.id.uuidString.lowercased()
    }

    public init(
        move: SessionProjectMoveRequest, caller: OrchestratorMessageCaller? = nil, createdAt: Date = Date(),
    ) throws {
        self.move = move; self.caller = caller; self.createdAt = createdAt
        try validate()
    }

    public func validate() throws {
        try move.validate()
        guard createdAt.timeIntervalSince1970.isFinite else { throw SessionProjectMoveInboxError.invalid("created_at") }
        guard let caller else { return }
        guard UUID(uuidString: caller.accountID) != nil, Self.validText(caller.threadID, limit: 1024),
              caller.cwd.hasPrefix("/"), Self.validText(caller.cwd, limit: 4096) else {
            throw SessionProjectMoveInboxError.invalid("caller")
        }
        if !caller.isManaged {
            let name = caller.sessionID.dropFirst(OrchestratorMessageCaller.externalPrefix.count)
            guard caller.sessionID.hasPrefix(OrchestratorMessageCaller.externalPrefix),
                  !name.isEmpty, name.count <= 80,
                  name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }),
                  UUID(uuidString: caller.threadID) != nil else {
                throw SessionProjectMoveInboxError.invalid("caller")
            }
        }
    }

    /// Creation time alone may change when a caller retries its original request ID.
    public func hasSameIntent(as other: Self) -> Bool {
        move == other.move && caller == other.caller
    }

    private enum CodingKeys: String, CodingKey { case move, caller, createdAt }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            move: values.decode(SessionProjectMoveRequest.self, forKey: .move),
            caller: values.decodeIfPresent(OrchestratorMessageCaller.self, forKey: .caller),
            createdAt: values.decode(Date.self, forKey: .createdAt),
        )
    }

    static func validText(_ value: String, limit: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= limit && !value.contains { $0.isNewline || $0 == "\0" }
    }
}

public enum SessionProjectMovePhase: String, Codable, Sendable {
    case queued, moving, moved, refused, unknown
}

public struct SessionProjectMoveReceipt: Codable, Equatable, Sendable {
    public let request: SessionProjectMoveControlRequest
    public var phase: SessionProjectMovePhase
    public var updatedAt: Date
    public var proof: SessionProjectMoveProof?
    public var detail: String?
    /// Assigned under the existing inbox lock, after native and persistence confirmation.
    public var completionOrdinal: Int?
    public var sourceLaunchReceiptID: UUID?
    public var sourceHandoffIntentID: String?
    public var sourceAssignmentSHA256: String?

    public init(
        request: SessionProjectMoveControlRequest, phase: SessionProjectMovePhase, updatedAt: Date,
        proof: SessionProjectMoveProof?, detail: String?, completionOrdinal: Int? = nil,
        sourceLaunchReceiptID: UUID? = nil, sourceAssignmentSHA256: String? = nil,
        sourceHandoffIntentID: String? = nil,
    ) {
        self.request = request; self.phase = phase; self.updatedAt = updatedAt; self.proof = proof; self.detail = detail
        self.completionOrdinal = completionOrdinal; self.sourceLaunchReceiptID = sourceLaunchReceiptID
        self.sourceAssignmentSHA256 = sourceAssignmentSHA256
        self.sourceHandoffIntentID = sourceHandoffIntentID
    }

    func validate() throws {
        try request.validate()
        guard (sourceLaunchReceiptID == nil) == (sourceAssignmentSHA256 == nil),
              (sourceLaunchReceiptID == nil) == (sourceHandoffIntentID == nil),
              sourceHandoffIntentID.map({ $0.hasPrefix("worker-handoff:") && $0.utf8.count <= 256 }) ?? true,
              sourceAssignmentSHA256
              .map({ $0.count == 64 && $0.allSatisfy { "0123456789abcdef".contains($0) } }) ?? true else {
            throw SessionProjectMoveInboxError.invalid("source_assignment")
        }
        guard updatedAt.timeIntervalSince1970.isFinite, detail.map({ $0.utf8.count <= 8192 }) ?? true else {
            throw SessionProjectMoveInboxError.invalid("result")
        }
        guard phase != .moved || proof != nil else { throw SessionProjectMoveInboxError.invalid("proof") }
        guard phase != .moved || (completionOrdinal.map { $0 > 0 } ?? false) else {
            throw SessionProjectMoveInboxError.invalid("completion_ordinal")
        }
        guard let proof else { return }
        guard SessionProjectMoveControlRequest.validText(proof.threadID, limit: 1024),
              proof.workingDirectory.hasPrefix("/"),
              SessionProjectMoveControlRequest.validText(proof.workingDirectory, limit: 4096),
              SessionProjectMoveControlRequest.validText(proof.runtimeIdentifier, limit: 1024),
              proof.goalSHA256.count == 64,
              proof.goalSHA256.allSatisfy({ "0123456789abcdef".contains($0) }),
              proof.goalIdentitySHA256
              .map({ $0.count == 64 && $0.allSatisfy { "0123456789abcdef".contains($0) } }) ?? true,
              [proof.goalCreatedAt, proof.goalTokensUsed, proof.goalTimeUsedSeconds]
              .allSatisfy({ $0.map { $0 >= 0 } ?? true }),
              phase != .moved || (proof.threadID == request.move.source.threadID
                  && proof.workingDirectory == request.move.destination.workingDirectory) else {
            throw SessionProjectMoveInboxError.invalid("proof")
        }
    }
}

public enum SessionProjectMoveInboxError: LocalizedError, Equatable {
    case invalid(String), conflict, notFound, busy

    public var errorDescription: String? {
        switch self {
        case let .invalid(field): "INVALID_ARGUMENT: \(field)"
        case .conflict: "REQUEST_CONFLICT: request_id belongs to another project move intent or state."
        case .notFound: "REQUEST_NOT_FOUND: no project move receipt exists."
        case .busy: "REQUEST_BUSY: retry the same request_id."
        }
    }
}
