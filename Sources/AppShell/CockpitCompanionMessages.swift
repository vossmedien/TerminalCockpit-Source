import CockpitInboxFeature
import CompanionAPI
import CoreDomain
import Foundation
import Observation
import ReleaseChannelFeature

/// Publication sources can temporarily return only a short live fragment. Retain the known
/// bounded window for the same native conversation, never across an account/thread change.
@MainActor
@Observable
final class CockpitCompanionMessages {
    static let shared = CockpitCompanionMessages()

    struct Reference: Equatable {
        let accountID: AccountID
        let threadID: String?
        let isClaude: Bool
        let path: String
    }

    struct Entry: Equatable {
        let reference: Reference
        let messages: [CompanionSessionSnapshot.Message]
    }

    private(set) var entries: [SessionID: Entry] = [:]
    /// The last source window per session. A transcript re-read parses fresh strings every tick, so
    /// an unchanged window is recognized by its bytes instead of a Unicode-normalizing comparison.
    @ObservationIgnored private var lastIncoming: [SessionID: [CompanionSessionSnapshot.Message]] = [:]

    func retain(_ sessions: [WorkspaceSession]) {
        let ids = Set(sessions.map(\.id))
        for id in entries.keys where !ids.contains(id) {
            entries[id] = nil
        }
        for id in lastIncoming.keys where !ids.contains(id) {
            lastIncoming[id] = nil
        }
    }

    func merge(
        _ incoming: [CompanionSessionSnapshot.Message], for session: WorkspaceSession,
    ) -> [CompanionSessionSnapshot.Message] {
        let reference = Reference(
            accountID: session.accountID, threadID: session.threadID,
            isClaude: session.isClaudeSession, path: session.path,
        )
        let retained = entries[session.id].flatMap { $0.reference == reference ? $0.messages : nil }
        let old = retained ?? []
        // Merging an unchanged source window into its own result is a no-op.
        if retained != nil, lastIncoming[session.id].map({ Self.identical($0, incoming) }) == true
            || Self.identical(incoming, old) {
            return old
        }
        let result = CompanionMessageHistory.merge(old, incoming: incoming)
        lastIncoming[session.id] = incoming
        if retained == nil || !Self.identical(result, old) {
            entries[session.id] = Entry(reference: reference, messages: result)
        }
        return result
    }

    /// Byte-identical windows; canonically equal but differently encoded text merges as before.
    nonisolated static func identical(
        _ left: [CompanionSessionSnapshot.Message], _ right: [CompanionSessionSnapshot.Message],
    ) -> Bool {
        left.count == right.count && zip(left, right).allSatisfy { lhs, rhs in
            lhs.at == rhs.at && lhs.id == rhs.id && lhs.isObservedTime == rhs.isObservedTime
                && sameBytes(lhs.text, rhs.text)
        }
    }

    private nonisolated static func sameBytes(_ left: String, _ right: String) -> Bool {
        guard left.utf8.count == right.utf8.count else { return false }
        var left = left, right = right
        return left.withUTF8 { lhs in
            right.withUTF8 { rhs in
                guard let lhsBase = lhs.baseAddress, let rhsBase = rhs.baseAddress else { return true }
                return memcmp(lhsBase, rhsBase, lhs.count) == 0
            }
        }
    }
}
