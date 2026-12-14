import CockpitInboxFeature
import CompanionAPI
import CoreDomain
import Foundation
import ReleaseChannelFeature

/// The iPhone's session rows, rebuilt only on change (ADR 0043, P1c). The companion tick mirrored all
/// ~580 sessions every 5 s (sample of build 1616: the tick ~25 % of the main thread), although almost
/// all of them are closed and unchanged. A row with a key is kept while
/// - its key (what the tick already knows about the session) is unchanged,
/// - it is younger than its share of `maximumAge`, for inputs the key does not name, and
/// - `reusable` accepts it (file links that outlast the next rebuild).
/// A row without a key, a running or live session, is built on every tick as before.
@MainActor
final class CockpitCompanionRowMemo<Key: Equatable, Row> {
    private struct Entry {
        let key: Key
        let row: Row
        let builtAt: Date
    }

    let maximumAge: TimeInterval
    private var entries: [SessionID: Entry] = [:]
    private(set) var builds = 0

    init(maximumAge: TimeInterval) {
        self.maximumAge = maximumAge
    }

    func row(
        for id: SessionID, key: Key?, now: Date, reusable: (Row) -> Bool = { _ in true }, build: () -> Row,
    ) -> Row {
        if let key, let entry = entries[id], entry.key == key, now >= entry.builtAt,
           now.timeIntervalSince(entry.builtAt) < age(of: id), reusable(entry.row) {
            return entry.row
        }
        let row = build()
        builds += 1
        entries[id] = key.map { Entry(key: $0, row: row, builtAt: now) }
        return row
    }

    /// Half to all of `maximumAge`, fixed per session, so rows built in one tick expire spread out.
    func age(of id: SessionID) -> TimeInterval {
        maximumAge * (0.5 + Double(id.rawValue.uuid.0) / 510)
    }

    func retain(_ ids: Set<SessionID>) {
        entries = entries.filter { ids.contains($0.key) }
    }
}

/// What the companion tick knows about a resting session before building its row.
struct CockpitCompanionRowKey: Equatable {
    let threadID: String?
    let accountID: AccountID
    let names: [String]
    let activity: WorkspaceSession.Activity
    let restoration: WorkspaceSession.Restoration
    let updatedAt: Date
    let task: OrchestrationTask?
    let signals: SessionStatus.Signals
    let asksApproval: Bool
    let statusSince: Date?
    let lastMessage: String?
    let history: [CompanionSessionSnapshot.Message]
    let summary: CompanionSessionSummary?
    let level: CompanionAccessLevel
}

@MainActor
enum CockpitCompanionRows {
    static let memo = CockpitCompanionRowMemo<CockpitCompanionRowKey, CompanionSessionSnapshot>(maximumAge: 60)

    /// A kept row's file links must outlast its next rebuild; `publish` renews them a minute before expiry.
    static func linksOutlast(_ row: CompanionSessionSnapshot, now: Date) -> Bool {
        (row.fileLinks ?? []).allSatisfy { $0.expiresAt > now.addingTimeInterval(memo.maximumAge + 60) }
    }
}

extension CockpitRootView {
    /// Nil for a session that runs or shows live text: its row is built on every tick.
    func companionRowKey(
        _ session: WorkspaceSession, task: OrchestrationTask?, signals: SessionStatus.Signals, asksApproval: Bool,
        batch: CompanionSessionBatch,
    ) -> CockpitCompanionRowKey? {
        guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true,
              orchestration?.liveSnapshots[session.id] == nil,
              ClaudeActivityMonitor.shared.recentReplies[session.id]?.isEmpty != false else { return nil }
        return CockpitCompanionRowKey(
            threadID: session.threadID, accountID: session.accountID,
            names: [session.project, session.session, session.account, session.model, session.path],
            activity: session.activity, restoration: session.restoration, updatedAt: session.updatedAt,
            task: task, signals: signals, asksApproval: asksApproval,
            statusSince: CockpitQuestionLoop.waitingSince[session.id], lastMessage: batch.lastMessages[session.id],
            history: companionHistoryReference(session).map { CockpitCompanionHistory.shared.messages(for: $0) } ?? [],
            summary: summaries.result(for: session), level: CockpitCompanion.shared.level,
        )
    }
}
