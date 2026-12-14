import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import CryptoKit
import Foundation

enum SessionProjectMoveNativeGoal {
    static func freeze(
        _ goal: ThreadGoal?, threadID: String, client: CodexAppServerClient,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> ThreadGoal? {
        guard let original = goal, ![.paused, .complete].contains(original.status) else { return goal }
        try await authorize()
        guard try await client.readGoal(threadID: threadID) == goal else {
            throw SessionProjectMoveError.sourceChanged
        }
        let paused = try await client.setGoalStatus(
            threadID: threadID,
            status: .paused,
            origin: .user,
            authorize: authorize,
        )
        guard preservesIdentity(paused, goal), paused?.status == .paused else {
            throw SessionProjectMoveError.nativeUnconfirmed
        }
        return paused
    }

    static func releaseAndRestore(
        original: ThreadGoal?, frozen: ThreadGoal?, threadID: String, client: CodexAppServerClient,
        authorize: @escaping @Sendable () async throws -> Void = {},
    ) async throws -> ThreadGoal? {
        guard try await client.readGoal(threadID: threadID) == frozen else {
            throw SessionProjectMoveError.nativeUnconfirmed
        }
        try await client.releaseThreadWriter(id: threadID)
        let thread = try await client.readThread(id: threadID).thread
        guard thread.status.objectValue?["type"]?.stringValue == "notLoaded" else {
            throw SessionProjectMoveError.nativeUnconfirmed
        }
        if let original, original.status != frozen?.status {
            try await authorize()
            let restored = try await client.setGoalStatus(
                threadID: threadID, status: original.status, origin: .user, authorize: authorize,
            )
            guard preservesIdentity(restored, original), restored?.status == original.status else {
                throw SessionProjectMoveError.nativeUnconfirmed
            }
        }
        let final = try await client.readGoal(threadID: threadID)
        guard preservesIdentity(final, original), final?.status == original?.status else {
            throw SessionProjectMoveError.nativeUnconfirmed
        }
        return final
    }

    static func preservesIdentity(_ lhs: ThreadGoal?, _ rhs: ThreadGoal?) -> Bool {
        guard let lhs, let rhs else { return lhs == rhs }
        return lhs.threadId == rhs.threadId && lhs.createdAt == rhs.createdAt && lhs.objective == rhs.objective
            && lhs.tokenBudget == rhs.tokenBudget && lhs.tokensUsed == rhs.tokensUsed
            && lhs.timeUsedSeconds == rhs.timeUsedSeconds
    }

    static func proof(
        _ request: SessionProjectMoveRequest, runtimeIdentifier: String, goal: ThreadGoal?,
    ) throws -> SessionProjectMoveProof {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var identity = try JSONSerialization.jsonObject(with: encoder.encode(goal), options: [.fragmentsAllowed])
            as? [String: Any]
        identity?.removeValue(forKey: "updatedAt")
        let data = try identity.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
            ?? Data("null".utf8)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        // Native identity is thread + creation, while objective/budget may be edited between moves.
        // Every individual move still compares the complete original Goal and exact usage below.
        for key in ["status", "tokensUsed", "timeUsedSeconds", "objective", "tokenBudget"] {
            identity?.removeValue(forKey: key)
        }
        let stable = try identity.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
            ?? Data("null".utf8)
        let goalIdentity = SHA256.hash(data: stable).map { String(format: "%02x", $0) }.joined()
        return .init(
            threadID: request.source.threadID, workingDirectory: request.destination.workingDirectory,
            runtimeIdentifier: runtimeIdentifier, goalSHA256: digest, goalCreatedAt: goal?.createdAt,
            goalTokensUsed: goal?.tokensUsed, goalTimeUsedSeconds: goal?.timeUsedSeconds,
            goalIdentitySHA256: goalIdentity,
        )
    }
}
