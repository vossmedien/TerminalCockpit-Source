import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import OrchestrationFeature

public extension CodexOrchestrationRuntime {
    func reconcile(
        _ decision: OrchestrationDecision,
        for context: OrchestrationSessionContext,
    ) async throws -> OrchestrationDeliveryReceipt? {
        guard [.sending, .unknown].contains(decision.deliveryState),
              let targetThreadID = decision.target.threadID,
              let currentThreadID = context.identity.threadID,
              let instruction = decision.deliveredInstruction,
              !instruction.isEmpty,
              attachedContexts[context.identity] == context
        else { throw OrchestrationError.notManaged }
        guard decision.target.accountID == context.identity.accountID,
              targetThreadID == currentThreadID
        else { throw OrchestrationError.permissionChanged }

        let connection = try await connection(for: context.identity.accountID)
        guard connection.endpoint.runtimeIdentifier == context.identity.runtimeIdentifier else {
            throw OrchestrationError.permissionChanged
        }

        guard let matchedTurnID = try await Self.deliveryTurnID(
            client: connection.client, threadID: currentThreadID,
            actionID: decision.actionID.uuidString, instruction: instruction,
        ) else { return nil }
        return OrchestrationDeliveryReceipt(turnID: matchedTurnID, appliedModel: nil)
    }
}

extension CodexOrchestrationRuntime {
    static func deliveryTurnID(
        client: CodexAppServerClient, threadID: String, actionID: String, instruction: String,
    ) async throws -> String? {
        var cursor: String?
        var cursors = Set<String>(), identities = Set<String>()
        // One bounded thread-wide scan, not a separate full item catalog for each of 60 turns.
        for _ in 0 ..< 512 {
            try Task.checkCancellation()
            let page: ThreadItemsListResult
            do {
                page = try await client.listThreadItems(
                    threadID: threadID, cursor: cursor, limit: 1, sortDirection: .descending,
                )
            } catch where Self.itemReadUnavailable(error) {
                return nil
            }
            for entry in page.data {
                guard !entry.turnId.isEmpty, let id = entry.item.objectValue?["id"]?.stringValue,
                      !id.isEmpty, identities.insert(entry.turnId + ":" + id).inserted else { return nil }
                if Self.clientID(in: entry.item) == actionID {
                    guard Self.userMessageText(in: entry.item) == instruction else { return nil }
                    // Native clientId is the exact action UUID; older items cannot invalidate this receipt.
                    return entry.turnId
                }
            }
            cursor = page.nextCursor
            guard let next = cursor else { break }
            guard !next.isEmpty, cursors.insert(next).inserted else { return nil }
        }
        return nil
    }

    private static func clientID(in item: JSONValue) -> String? {
        guard item.objectValue?["type"]?.stringValue == "userMessage" else { return nil }
        return item.objectValue?["clientId"]?.stringValue
    }

    private static func userMessageText(in item: JSONValue) -> String? {
        guard let content = item.objectValue?["content"]?.arrayValue else { return nil }
        let text = content.compactMap { value -> String? in
            guard value.objectValue?["type"]?.stringValue == "text" else { return nil }
            return value.objectValue?["text"]?.stringValue
        }
        return text.isEmpty ? nil : text.joined(separator: "\n")
    }
}
