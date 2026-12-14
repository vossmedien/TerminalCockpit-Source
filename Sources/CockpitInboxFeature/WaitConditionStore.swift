import Foundation

/// Wait conditions live as `wait-<id>.json` in the shared inbox, written atomically like every other
/// inbox file, so a wait outlives the helper, the tile's turn and an app restart. The helper writes
/// and cancels; the app settles. Both replace the whole file; the last writer wins, and either
/// result is safe (a cancelled wait that was just woken stays woken once).
public extension DelegationInbox {
    static func waitConditionFileName(_ id: String) -> String {
        "wait-\(id).json"
    }

    func save(_ condition: WaitCondition) throws {
        guard WaitCondition.isValidID(condition.id) else { throw WaitConditionStoreError.invalidID }
        try write(condition, name: Self.waitConditionFileName(condition.id))
    }

    /// Every readable wait record, open and settled, oldest first. Unchanged files come from the
    /// shared decode cache, so a pass on every inbox change does not decode the retained records again.
    func waitConditions() -> [WaitCondition] {
        let names = (try? InboxListingCache.shared.names(in: directory)) ?? []
        return names.filter { $0.hasPrefix("wait-w-") && $0.hasSuffix(".json") }
            .compactMap { name -> WaitCondition? in
                let cached = try? InboxReceiptCache.shared.value(at: directory.appending(path: name)) { url in
                    try Self.decodeWaitCondition(Data(contentsOf: url))
                }
                guard let condition = cached ?? nil, Self.waitConditionFileName(condition.id) == name else {
                    return nil
                }
                return condition
            }
            .sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt }
    }

    func openWaitConditions(waiter sessionID: String? = nil) -> [WaitCondition] {
        waitConditions().filter { condition in
            condition.isOpen && sessionID.map { condition.waiterSessionID == $0.lowercased() } ?? true
        }
    }

    func waitCondition(id: String) -> WaitCondition? {
        guard WaitCondition.isValidID(id) else { return nil }
        let url = directory.appending(path: Self.waitConditionFileName(id))
        return (try? Data(contentsOf: url)).flatMap { try? Self.decodeWaitCondition($0) }
    }

    /// Records the one outcome of an open wait; a settled wait keeps its first outcome.
    @discardableResult
    func settleWaitCondition(
        _ id: String, outcome: WaitCondition.Outcome, observedState: String?, at now: Date,
    ) throws -> WaitCondition? {
        guard var condition = waitCondition(id: id), condition.isOpen else { return nil }
        condition.outcome = outcome
        condition.observedState = observedState
        condition.settledAt = now
        try save(condition)
        return condition
    }

    /// A routed note from `senderID` to `targetID` settles that session's open note waits on the sender.
    @discardableResult
    func settleNoteWaits(senderID: String, targetID: String, at now: Date) throws -> [WaitCondition] {
        let sender = senderID.lowercased()
        return try openWaitConditions(waiter: targetID)
            .filter { $0.kind == .note && $0.target.lowercased() == sender && $0.createdAt <= now }
            .compactMap { try settleWaitCondition($0.id, outcome: .satisfied, observedState: "delivered", at: now) }
    }

    /// Removes settled records past `WaitCondition.retention`; open waits stay whatever their age.
    func pruneWaitConditions(now: Date) {
        for condition in waitConditions() {
            guard let settled = condition.settledAt,
                  now.timeIntervalSince(settled) > WaitCondition.retention else { continue }
            try? FileManager.default.removeItem(at: directory.appending(path: Self.waitConditionFileName(condition.id)))
        }
    }
}

private extension DelegationInbox {
    static func decodeWaitCondition(_ data: Data) throws -> WaitCondition {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(WaitCondition.self, from: data)
    }
}

public enum WaitConditionStoreError: Error, Equatable, Sendable {
    case invalidID
}
