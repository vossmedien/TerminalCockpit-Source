import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import Foundation

extension AppServerSessionSource: CodexNativeTurnResultReading {
    public func nativeTurnResult(threadID: String, turnID: String) async throws -> CodexNativeTurnResult {
        guard !threadID.isEmpty, !turnID.isEmpty else {
            throw CodexAppServerError.invalidMessage("native_result_empty_identity")
        }
        let client = try await appServerConnection()
        guard try await client.readThread(id: threadID, includeTurns: false).thread.id == threadID else {
            throw CodexAppServerError.invalidMessage("native_result_thread_mismatch")
        }
        var cursor: String?
        var visited = Set<String>()
        for _ in 0 ..< 3 {
            try Task.checkCancellation()
            let page = try await client.listTurns(
                threadID: threadID, cursor: cursor, limit: 20, sortDirection: .descending, itemsView: .notLoaded,
            )
            if let turn = page.data.first(where: { $0.id == turnID }) {
                let items = try await Self.readNativeConversationItems(
                    client: client, threadID: threadID, turnID: turnID, types: ["agentMessage"],
                )
                return Self.nativeResult(threadID: threadID, turn: .init(
                    id: turn.id, status: turn.status, items: items,
                    startedAt: turn.startedAt, completedAt: turn.completedAt,
                ))
            }
            guard let next = page.nextCursor else {
                return .init(threadID: threadID, turnID: turnID, lookup: .missing)
            }
            guard visited.insert(next).inserted else { break }
            cursor = next
        }
        return .init(threadID: threadID, turnID: turnID, lookup: .searchLimited)
    }

    static func nativeResult(threadID: String, turn: TurnRecord) -> CodexNativeTurnResult {
        let final = answer(in: turn, phase: "final_answer")
        let legacy = final == nil ? answer(in: turn, phase: nil) : nil
        let text = final ?? legacy
        let maximumCharacters = 6000
        let status = turn.status.stringValue ?? turn.status.objectValue?["type"]?.stringValue ?? "unknown"
        return .init(
            threadID: threadID, turnID: turn.id, lookup: .found,
            status: CodexNativeTurnResultStatus(rawValue: status) ?? .unknown,
            response: text.map { .init(
                text: String($0.prefix(maximumCharacters)),
                coverage: final != nil ? .explicitFinal : .legacyUnphased,
                clipped: $0.count > maximumCharacters,
            ) },
            startedAt: turn.startedAt, completedAt: turn.completedAt,
        )
    }

    private static func answer(in turn: TurnRecord, phase: String?) -> String? {
        let parts = turn.items.compactMap { item -> String? in
            guard let fields = item.objectValue, fields["type"]?.stringValue == "agentMessage",
                  phase.map({ fields["phase"]?.stringValue == $0 })
                  ?? (fields["phase"] == nil || fields["phase"] == .null),
                  let text = fields["text"]?.stringValue, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            return text
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }
}
