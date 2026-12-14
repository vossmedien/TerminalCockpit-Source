import Foundation

/// Reattaches tiles to the PTY host off the main actor (TC#84): reading the replay, connecting
/// and the attach request run on a background queue; the main actor only picks the next tile.
///
/// Shown tiles go first. Starts made in one main-actor turn (a restored workspace starts all of
/// its tiles in one sweep) are collected before the first pick, and the pick asks each tile
/// again, so a tile shown while it waited moves ahead.
///
/// Jobs of one label (the session key) run one at a time, in the order they were queued: the
/// host hands a session to the latest attach and closes the one before, so the newest start of
/// a key must attach last, never a waiting job of a tile that restarted or reopened meanwhile.
@MainActor
final class TerminalAttachQueue {
    /// At most this many attachments at once. A job holds its slot until its tile queued the
    /// whole replay for the parser (`HostStream.connect` waits for `releaseReplay`), so at most
    /// four replays (up to 2 MiB each) are read and not yet handed on. Replays still waiting on
    /// their `reopen` connection stay in the host's outbox until read; the limit does not bound
    /// those. The host serves every connection on one loop with 64 KiB per connection and turn,
    /// so more parallel replays do not finish sooner; they only let hidden tiles compete with the
    /// shown ones for the host loop and the parse queues. Four keeps the host loop busy while a
    /// shown tile never waits behind more than three others.
    static let defaultLimit = 4
    static let shared = TerminalAttachQueue()
    /// Remote tiles (ADR 0063) have their own slots: a slow tunnel must not hold back local tiles.
    static let remote = TerminalAttachQueue(reportsVisibleReady: false)

    struct Job {
        let id: UInt64
        let label: String
        let enqueuedAt: ContinuousClock.Instant
        let isVisible: @MainActor () -> Bool
        let work: @Sendable () -> Void
    }

    private let limit: Int
    /// `attach-visible-ready` speaks for this Mac's tiles; a slow tunnel must not shift it.
    private let reportsVisibleReady: Bool
    private var waiting: [Job] = []
    private var running: [Job] = []
    private var pickScheduled = false
    private var nextID: UInt64 = 0
    /// Labels in the order their attachment began; bounded, for tests and diagnostics.
    private(set) var startOrder: [String] = []

    init(limit: Int = TerminalAttachQueue.defaultLimit, reportsVisibleReady: Bool = true) {
        self.reportsVisibleReady = reportsVisibleReady
        self.limit = max(1, limit)
    }

    var pendingCount: Int {
        waiting.count + running.count
    }

    /// Queues `work`, which runs off the main actor and must finish (succeed or fail) on its own.
    /// `label` names the session key; jobs of one key never run at the same time.
    func enqueue(label: String, isVisible: @escaping @MainActor () -> Bool, work: @escaping @Sendable () -> Void) {
        nextID += 1
        waiting.append(Job(id: nextID, label: label, enqueuedAt: .now, isVisible: isVisible, work: work))
        schedulePick()
    }

    private func schedulePick() {
        guard !pickScheduled else { return }
        pickScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.pickScheduled = false
                self?.startWaiting()
            }
        }
    }

    private func startWaiting() {
        while running.count < limit, let index = nextIndex() {
            let job = waiting.remove(at: index)
            running.append(job)
            startOrder.append(job.label)
            if startOrder.count > 64 {
                startOrder.removeFirst(startOrder.count - 64)
            }
            let startedAt = ContinuousClock.now
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                job.work()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.finish(job, startedAt: startedAt) }
                }
            }
        }
    }

    /// The first shown job, else the first one, among the oldest waiting job of each key that has
    /// no job running.
    private func nextIndex() -> Int? {
        var blocked = Set(running.map(\.label))
        var first: Int?
        for (index, job) in waiting.enumerated() where blocked.insert(job.label).inserted {
            if job.isVisible() {
                return index
            }
            first = first ?? index
        }
        return first
    }

    private func finish(_ job: Job, startedAt: ContinuousClock.Instant) {
        running.removeAll { $0.id == job.id }
        let visible = job.isVisible()
        TerminalAttachMetrics.noteAttached(
            waited: startedAt - job.enqueuedAt, took: .now - startedAt, visible: visible,
            remaining: pendingCount,
        )
        if reportsVisibleReady, visible, !waiting.contains(where: { $0.isVisible() }),
           !running.contains(where: { $0.isVisible() }) {
            TerminalAttachMetrics.noteVisibleAttached()
        }
        startWaiting()
    }
}
