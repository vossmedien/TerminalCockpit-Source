import CompanionAPI
import CoreDomain
import Foundation

/// The canvas history feed's entries per session, rebuilt only for a session whose mirrored replies,
/// report, links or names changed. Every pass rebuilt all entries, hashing each message for its link
/// key (sample of build 1898: `CompanionSessionHistoryEntry.entries` ~49 of 2097 main-thread samples).
@MainActor
final class CanvasHistoryEntryCache {
    /// What a session's entries are built from (`CompanionSessionHistoryEntry.entries(in:)`).
    private struct Key: Equatable {
        let project: String
        let title: String
        let provider: String
        let account: String?
        let sourceAccountID: UUID?
        let sourceThreadID: String?
        let messages: [CompanionSessionSnapshot.Message]
        let summary: CompanionSessionSummary?
        let fileLinks: [CompanionFileReference]?

        init(_ session: CompanionSessionSnapshot) {
            project = session.project
            title = session.title
            provider = session.provider
            account = session.account
            sourceAccountID = session.sourceAccountID
            sourceThreadID = session.sourceThreadID
            messages = session.messages
            summary = session.summary
            fileLinks = session.fileLinks
        }
    }

    static let shared = CanvasHistoryEntryCache()
    private var cached: [UUID: (key: Key, entries: [CompanionSessionHistoryEntry])] = [:]
    private var lastSequence: (keys: [UUID: Key], order: [UUID], result: [CompanionSessionHistoryEntry])?
    /// Sessions whose entries were built rather than reused; tests read it.
    private(set) var builds = 0

    /// The same entries, in the same order, as `CompanionSessionHistoryEntry.entries(in: sessions)`.
    /// Sessions not passed leave the cache.
    func entries(in sessions: [CompanionSessionSnapshot]) -> [CompanionSessionHistoryEntry] {
        var next: [UUID: (key: Key, entries: [CompanionSessionHistoryEntry])] = [:]
        var nextKeys: [UUID: Key] = [:]
        var order: [UUID] = []
        order.reserveCapacity(sessions.count)
        var allReusedInSameOrder = lastSequence?.order.count == sessions.count
        var perSession: [[CompanionSessionHistoryEntry]] = []
        perSession.reserveCapacity(sessions.count)
        for (index, session) in sessions.enumerated() {
            let key = Key(session)
            order.append(session.sessionID)
            nextKeys[session.sessionID] = key
            let reused = next[session.sessionID] ?? cached[session.sessionID]
            let entries: [CompanionSessionHistoryEntry]
            if let reused, reused.key == key {
                entries = reused.entries
                if allReusedInSameOrder,
                   lastSequence?.order[index] != session.sessionID || lastSequence?.keys[session.sessionID] != key {
                    allReusedInSameOrder = false
                }
            } else {
                entries = CompanionSessionHistoryEntry.entries(in: [session])
                builds += 1
                allReusedInSameOrder = false
            }
            next[session.sessionID] = (key, entries)
            perSession.append(entries)
        }
        cached = next
        if allReusedInSameOrder, let preserved = lastSequence?.result {
            return preserved
        }
        let result = perSession.flatMap(\.self)
        lastSequence = (nextKeys, order, result)
        return result
    }
}

/// The feed's projection in the primary window, keyed by what observation does not see.
struct CanvasHistoryKey: Equatable {
    let windowID: UUID
    let scope: CanvasProjectScope
    let nativeHistory: Int
}

extension CockpitRootView {
    /// The canvas feed's window for `scope`, computed off the body: its sources (every session's
    /// replies, live snapshots and reports) re-render only the feed, and only when it changed. While
    /// the hub serves the window, the entries are the canvas history area's (`CockpitCanvasArea`,
    /// TC#88), projected outside any body and only on a changed input; otherwise the memo
    /// (`CockpitPresentationFactsMemo.canvasHistory`).
    func canvasHistory(scope: CanvasProjectScope) -> [CompanionSessionHistoryEntry] {
        // Like the board's memo, outside any facts computation's reading (`CockpitFactsClock`).
        let entries = {
            CockpitFactsClock.$reading.withValue(nil) {
                CanvasHistoryEntryCache.shared.entries(in: companionSessions())
            }
        }
        let compute = { scope.filter(entries: entries()) }
        guard isPrimaryWindow else { return compute() }
        if CockpitProjectionAreas.serves(self) {
            return CockpitCanvasArea.shared.history(
                scope: scope, key: CockpitCompanionHistory.shared.revision,
            ) { CockpitCanvasHistoryRow(entries: entries()) }
        }
        let key = CanvasHistoryKey(
            windowID: currentWindowID, scope: scope, nativeHistory: CockpitCompanionHistory.shared.revision,
        )
        return CockpitPresentationFactsMemo.canvasHistory.facts(key: key, compute: compute)
    }
}
