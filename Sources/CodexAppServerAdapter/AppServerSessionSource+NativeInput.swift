import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import Foundation

extension AppServerSessionSource: CodexNativeInputObserving {
    public func nativeHistoryExists(workingDirectory: String) async throws -> Bool {
        try await scanNativeThreads(workingDirectory: workingDirectory) { $0.cwd == workingDirectory }
    }

    public func nativeThreadIDs(workingDirectory: String, createdIn window: ClosedRange<Date>) async throws
        -> [String] {
        // The native API reports whole seconds; widen to full seconds so a boundary thread is never missed.
        let lower = floor(window.lowerBound.timeIntervalSince1970)
        let upper = ceil(window.upperBound.timeIntervalSince1970)
        var found: [String] = []
        _ = try await scanNativeThreads(workingDirectory: workingDirectory) { thread in
            if thread.cwd == workingDirectory, (lower ... upper).contains(Double(thread.createdAt)),
               !found.contains(thread.id) {
                found.append(thread.id)
            }
            return false
        }
        return found
    }

    /// Pages through live and archived threads of one cwd until `stop` matches; an unbounded or
    /// cycling cursor fails closed instead of claiming absence.
    private func scanNativeThreads(
        workingDirectory: String, stop: (ThreadRecord) -> Bool,
    ) async throws -> Bool {
        let client = try await appServerConnection()
        for archived in [false, true] {
            var cursor: String?
            var seen = Set<String>()
            for _ in 0 ..< 100 {
                let result = try await client.listThreads(.init(
                    cursor: cursor, limit: 100, sourceKinds: ThreadListParams.allSourceKinds,
                    cwd: workingDirectory, archived: archived, useStateDbOnly: false,
                ))
                if result.data.contains(where: stop) {
                    return true
                }
                guard let next = result.nextCursor else { break }
                guard seen.insert(next).inserted else { throw CodexInstructionSourceError.runtimeUnavailable }
                cursor = next
                if seen.count == 100 {
                    throw CodexInstructionSourceError.runtimeUnavailable
                }
            }
        }
        return false
    }

    public func nativeTurnIDs(threadID: String) async throws -> [String] {
        try await appServerConnection().listTurns(
            threadID: threadID, limit: 20, sortDirection: .descending, itemsView: .notLoaded,
        ).data.map(\.id)
    }

    public func nativeTurnAcceptingInput(
        threadID: String, text: String, since: Date, excludingTurnIDs: [String], nativeTargetTurnID: String?,
        clientUserMessageID: String?,
    ) async throws -> String? {
        let client = try await appServerConnection()
        let turns = try await client.listTurns(
            threadID: threadID, limit: 20, sortDirection: .descending, itemsView: .notLoaded,
        ).data
        let excluded = Set(excludingTurnIDs)
        for turn in turns {
            guard Self.canProveNativeInput(
                turn, since: since, excludingTurnIDs: excluded, nativeTargetTurnID: nativeTargetTurnID,
            ) else { continue }
            let items = try await Self.readNativeConversationItems(
                client: client, threadID: threadID, turnID: turn.id, types: ["userMessage"],
            )
            if items
                .contains(where: { Self.nativeInputMatches($0, text: text, clientUserMessageID: clientUserMessageID)
                }) {
                return turn.id
            }
        }
        // A TUI paste can land in a turn that was already active at the baseline read. The
        // persisted item API is not available on every CLI, so prove that case from the
        // original dated rollout record rather than treating the old turn ID as a new turn.
        let overlapping = Set(turns.compactMap { turn -> String? in
            guard Self.overlapsNativeInput(turn, since: since, excludingTurnIDs: excluded)
            else { return nil }
            return turn.id
        })
        if !overlapping.isEmpty,
           let path = try await client.readThread(id: threadID).thread.path,
           let proven = try await NativeQuestionRollout.proveUserInput(
               file: URL(fileURLWithPath: path),
               sessions: profile.historyDirectory.appending(path: "sessions", directoryHint: .isDirectory),
               threadID: threadID, turnIDs: overlapping, text: text, since: since,
           ) {
            return proven
        }
        return nil
    }

    static func overlapsNativeInput(_ turn: TurnRecord, since: Date, excludingTurnIDs: Set<String>) -> Bool {
        guard excludingTurnIDs.contains(turn.id),
              turn.startedAt.map({ Double($0) <= since.timeIntervalSince1970 }) == true
        else { return false }
        // The native turn API reports whole seconds; the rollout proof checks the precise time.
        return turn.completedAt.map { Double($0) >= floor(since.timeIntervalSince1970) } != false
    }

    static func canProveNativeInput(
        _ turn: TurnRecord, since: Date, excludingTurnIDs: Set<String>, nativeTargetTurnID: String?,
    ) -> Bool {
        guard !excludingTurnIDs.contains(turn.id) else { return false }
        if let nativeTargetTurnID {
            return turn.id == nativeTargetTurnID
        }
        return turn.startedAt.map { Double($0) >= floor(since.timeIntervalSince1970) } == true
    }

    public func nativeTurnStartedAfter(
        threadID: String, since: Date, excludingTurnIDs: [String],
    ) async throws -> String? {
        let turns = try await appServerConnection().listTurns(
            threadID: threadID, limit: 20, sortDirection: .descending, itemsView: .notLoaded,
        ).data
        return turns.first {
            !excludingTurnIDs.contains($0.id)
                && $0.startedAt.map { Double($0) >= floor(since.timeIntervalSince1970) } == true
        }?.id
    }

    static func nativeInputMatches(_ item: JSONValue, text: String, clientUserMessageID: String?) -> Bool {
        guard item.objectValue?["type"]?.stringValue == "userMessage",
              let content = item.objectValue?["content"]?.arrayValue else { return false }
        let texts = content.compactMap { item -> String? in
            guard item.objectValue?["type"]?.stringValue == "text" else { return nil }
            return item.objectValue?["text"]?.stringValue
        }
        guard texts.joined(separator: "\n") == text else { return false }
        return clientUserMessageID.map { item.objectValue?["clientId"]?.stringValue == $0 } ?? true
    }

    /// Retained rollout stores can expose full native turns while item paging is unsupported.
    /// This fallback proves conversational input/results only; NativeWork keeps its own reader.
    static func readNativeConversationItems(
        client: CodexAppServerClient, threadID: String, turnID: String, types: Set<String>,
    ) async throws -> [JSONValue] {
        guard !types.isEmpty, types.isSubset(of: ["userMessage", "agentMessage"]) else {
            throw CodexAppServerError.invalidMessage("native_conversation_invalid_types")
        }
        do {
            return try await readTurnItems(client: client, threadID: threadID, turnID: turnID, types: types)
        } catch let error as CodexAppServerError {
            guard requiresFullNativeConversationRead(error) else { throw error }
        }
        try Task.checkCancellation()
        // Full history can exceed the transport limit. Keep that receipt unresolved rather
        // than clipping proof; the paginated native item path remains preferred when available.
        let thread = try await client.readThread(id: threadID, includeTurns: true).thread
        return try fullNativeConversationItems(thread: thread, threadID: threadID, turnID: turnID, types: types)
    }

    static func requiresFullNativeConversationRead(_ error: CodexAppServerError) -> Bool {
        if case .server(code: -32601, message: _) = error {
            return true
        }
        return false
    }

    static func fullNativeConversationItems(
        thread: ThreadRecord, threadID: String, turnID: String, types: Set<String>,
    ) throws -> [JSONValue] {
        guard thread.id == threadID, !threadID.isEmpty, !turnID.isEmpty,
              !types.isEmpty, types.isSubset(of: ["userMessage", "agentMessage"]) else {
            throw CodexAppServerError.invalidMessage("native_conversation_identity_mismatch")
        }
        let turns = thread.turns.filter { $0.objectValue?["id"]?.stringValue == turnID }
        guard turns.count == 1, let fields = turns.first?.objectValue,
              fields["itemsView"]?.stringValue == "full", let items = fields["items"]?.arrayValue else {
            throw CodexAppServerError.invalidMessage("native_conversation_incomplete_turn")
        }
        var itemIDs = Set<String>()
        var matching: [JSONValue] = []
        for item in items {
            guard let id = item.objectValue?["id"]?.stringValue, !id.isEmpty,
                  itemIDs.insert(id).inserted, let type = item.objectValue?["type"]?.stringValue else {
                throw CodexAppServerError.invalidMessage("native_conversation_item_identity_mismatch")
            }
            if types.contains(type) {
                matching.append(item)
            }
        }
        return matching
    }
}
