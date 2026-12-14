import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature

struct CoordinatorContextUsage {
    let tokens: Int
    let contextWindow: Int?

    func needsCompaction(incomingBytes: Int) -> Bool {
        let threshold = min(120_000, contextWindow.map { $0 / 10 * 7 } ?? 120_000)
        // UTF-8 bytes are a conservative estimate, not a tokenizer or a billing estimate.
        return tokens >= max(0, threshold - min(incomingBytes, threshold))
    }
}

struct CoordinatorCompaction {
    let accountID: AccountID
    let threadID: String
    let continuation: AsyncStream<Bool>.Continuation
    var turnID: String?
    var itemID: String?
    var itemCompleted = false
    var failure: OrchestrationError?
}

extension CodexOrchestrationRuntime {
    static let compactionConfiguration: [String: JSONValue] = [
        "model_auto_compact_token_limit": .number(120_000),
        "model_auto_compact_token_limit_scope": .string("total"),
    ]

    func prepareEvaluationContext(
        accountID: AccountID, threadID: String, incomingBytes: Int, client: CodexAppServerClient,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        if let usage = contextUsage[threadID], !usage.needsCompaction(incomingBytes: incomingBytes) {
            return
        }
        // A restored thread without current usage is compacted once. Resume config can be ignored
        // for an already loaded native thread, so it is not sufficient as a preflight guarantee.
        try Task.checkCancellation()
        let result = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        compaction = .init(accountID: accountID, threadID: threadID, continuation: result.continuation)
        let timeout = Task {
            try? await Task.sleep(for: Self.coordinatorTurnTimeout)
            guard !Task.isCancelled else { return }
            result.continuation.finish()
        }
        defer {
            timeout.cancel()
            result.continuation.finish()
            compaction = nil
            currentEvaluation = nil
        }
        do {
            try await compactAndWait(threadID: threadID, client: client, result: result, authorize: authorize)
        } catch {
            if let turnID = compaction?.turnID {
                try? await client.interruptTurn(threadID: threadID, turnID: turnID)
            }
            throw error
        }
    }

    func updateCoordinatorContext(
        method: String, fields: [String: JSONValue], accountID: AccountID, threadID: String,
    ) {
        guard evaluationThreads[accountID] == threadID else { return }
        if method == "thread/tokenUsage/updated", let usage = fields["tokenUsage"]?.objectValue,
           let tokens = usage["last"]?.objectValue?["totalTokens"]?.integerValue, tokens >= 0 {
            contextUsage[threadID] = .init(
                tokens: tokens, contextWindow: usage["modelContextWindow"]?.integerValue,
            )
        }
        guard var pending = compaction, pending.accountID == accountID, pending.threadID == threadID,
              let turnID = fields["turnId"]?.stringValue ?? fields["turn"]?.objectValue?["id"]?.stringValue
        else { return }
        if method == "turn/started", pending.turnID == nil {
            pending.turnID = turnID
            currentEvaluation = .init(accountID: accountID, threadID: threadID, turnID: turnID)
        }
        guard pending.turnID == turnID else { return }
        Self.updateCompactionItem(&pending, method: method, fields: fields)
        if method == "turn/completed" {
            if fields["turn"]?.objectValue?["error"]?.objectValue?["codexErrorInfo"]?.stringValue
                == "contextWindowExceeded" {
                pending.failure = .contextWindowExceeded
            }
            compaction = pending
            let completed = Self.statusString(fields["turn"]?.objectValue?["status"] ?? .null) == "completed"
            pending.continuation.yield(completed && pending.itemCompleted)
            pending.continuation.finish()
        }
        compaction = pending
    }
}

extension CodexOrchestrationRuntime {
    static func startCompaction(
        client: CodexAppServerClient, threadID: String,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws {
        // Stdio rechecks after queueing on a separate task, outside the requesting task's context.
        _ = try await client.request(
            method: "thread/compact/start",
            params: ["threadId": threadID],
            as: JSONValue.self,
        ) {
            try await OrchestrationProviderEffect.$current.withValue(.compaction) {
                try await authorize?()
            }
        }
    }
}

private extension CodexOrchestrationRuntime {
    func compactAndWait(
        threadID: String, client: CodexAppServerClient,
        result: (stream: AsyncStream<Bool>, continuation: AsyncStream<Bool>.Continuation),
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws {
        try await withTaskCancellationHandler {
            try await Self.startCompaction(
                client: client, threadID: threadID, authorize: authorize,
            )
            for await completed in result.stream {
                try Task.checkCancellation()
                guard completed else { throw compaction?.failure ?? OrchestrationError.unavailable }
                return
            }
            try Task.checkCancellation()
            throw OrchestrationError.unavailable
        } onCancel: {
            result.continuation.finish()
        }
    }

    static func updateCompactionItem(
        _ pending: inout CoordinatorCompaction, method: String, fields: [String: JSONValue],
    ) {
        guard let item = fields["item"]?.objectValue, item["type"]?.stringValue == "contextCompaction",
              let itemID = item["id"]?.stringValue else { return }
        if method == "item/started", pending.itemID == nil {
            pending.itemID = itemID
        }
        if method == "item/completed", pending.itemID == itemID {
            pending.itemCompleted = true
        }
    }
}
