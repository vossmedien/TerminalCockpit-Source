import Foundation

public extension DelegationInbox {
    static let approvedStartPrefix = "approved-"

    func retainApprovedStart(_ start: some Encodable, id: String) throws {
        guard ExternalDelegationReceipt.isValidID(id) else { throw CocoaError(.fileWriteInvalidFileName) }
        try write(start, name: Self.approvedStartPrefix + id + ".json")
    }

    func approvedStart<Start: Decodable>(id: String, as _: Start.Type = Start.self) -> Start? {
        guard ExternalDelegationReceipt.isValidID(id) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let url = directory.appending(path: Self.approvedStartPrefix + id + ".json")
        return (try? Data(contentsOf: url)).flatMap { try? decoder.decode(Start.self, from: $0) }
    }

    /// IDs that still hold a start's content, whatever became of the start.
    func approvedStartIDs() -> Set<String> {
        let names = (try? InboxListingCache.shared.names(in: directory)) ?? []
        return Set(names.filter { $0.hasPrefix(Self.approvedStartPrefix) && $0.hasSuffix(".json") }.map {
            String($0.dropFirst(Self.approvedStartPrefix.count).dropLast(".json".count))
        })
    }

    func finishApprovedStart(_ id: String) {
        guard ExternalDelegationReceipt.isValidID(id) else { return }
        try? FileManager.default.removeItem(at: directory.appending(path: Self.approvedStartPrefix + id + ".json"))
    }

    /// An approved start that never began, back to its open question; a later state stays.
    func reopenApprovedStart(_ id: String) {
        guard sessionReceipt(id: id)?.state == .approved else { return }
        finishApprovedStart(id)
        settleSessionReceipt(id: id, state: .received)
    }

    @discardableResult
    func noteWaiting(id: String, reason: String) -> Bool {
        let stored = ExternalDelegationReceipt.redactedSummary(reason)
        return withdrawLockAttempt {
            guard var receipt = externalReceipt(id: id), receipt.state == .received, receipt.waitingFor != stored
            else { return false }
            receipt.waitingFor = stored
            return (try? save(receipt)) != nil
        } != nil
    }
}
