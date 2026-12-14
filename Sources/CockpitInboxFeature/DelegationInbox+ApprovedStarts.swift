import Foundation

/// An approved start used to live only in the task that ran it: the app replaced at 19:24:51 took
/// 307b8b60, approved at 19:24:55, with it, and its text with it (31.10.2026). Its content stays in
/// this file from before the receipt says `approved` until the receipt says something else. The
/// content is opaque here: what a start needs is the composition root's; whether one may run is the
/// native instruction journal's.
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

    /// Names why a request still waits; only a new reason writes, and `updatedAt` keeps the wait's start.
    /// #363: compared as stored, so a reason with a redacted part is noted once, not again on every pass; and
    /// only under the lock. False only when the lock stayed busy and nothing was noted.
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
