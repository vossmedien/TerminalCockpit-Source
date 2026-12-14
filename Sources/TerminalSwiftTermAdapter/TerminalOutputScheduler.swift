import Dispatch
import Foundation

/// What a tile reports to the scheduler before each pass (read on the main thread).
struct TerminalOutputPriority: Equatable, Sendable {
    /// The tile is the key window's first responder: its output goes first.
    var isFocused = false
    /// False while the tile's background parser still works through earlier output; the
    /// scheduler then leaves its output waiting, which back-pressures its host stream.
    var acceptsOutput = true
}

/// One tile's output waiting for the main thread (`HostStream`). The pending counters are
/// thread-safe; everything else is called on the main thread by the scheduler.
protocol TerminalOutputSource: AnyObject, Sendable {
    /// Bytes this source holds for the main thread.
    var pendingOutputBytes: Int { get }
    /// Whether an event (output or exit) waits for the main thread.
    var hasPendingOutputEvents: Bool { get }
    @MainActor var outputPriority: TerminalOutputPriority { get }
    /// Delivers the next unit (one output chunk or the exit) and returns its byte count;
    /// nil when nothing waited.
    @MainActor func deliverNextOutputUnit() -> Int?
    /// Resumes reading once its own backlog and the total allow it again.
    @MainActor func rebalanceReading(totalPending: Int)
}

/// The one place where host-stream output reaches the main thread (ADR 0038, Stufe 5; TC#82).
/// Each pass runs on the main queue behind the work that waited there, with a fixed time budget:
/// the focused tile first, then the tile that waited the most passes, then the largest backlog,
/// then in turn; one chunk per tile per round. A tile passed over moves ahead, so with n tiles
/// waiting each one advances within n passes however small the budget.
/// A small output shortly after a key in the focused tile skips the queue (`deliverImmediately`).
/// A total limit over all tiles makes each stream stop reading its socket, so the host keeps
/// its back-pressure instead of the app buffering 30 tiles' bursts.
final class TerminalOutputScheduler: @unchecked Sendable {
    struct Limits: Sendable {
        /// Main-thread time one pass may spend delivering; at least one unit always goes.
        var passBudget: Duration = .milliseconds(8)
        /// Pause before the next pass when only unfocused output is left after a full pass.
        var backgroundYield: Duration = .milliseconds(8)
        /// A stream stops reading above this backlog of its own (as before the scheduler).
        var streamPending = 64 * 1024
        /// Unfocused streams stop reading while all streams together hold more than this.
        var totalPending = 512 * 1024
        /// How long after the user's input in a tile its small outputs bypass the queue.
        var keystrokeWindow: Duration = .milliseconds(250)
        /// The largest backlog the keystroke path delivers outside a pass.
        var keystrokeOutput = 4 * 1024
    }

    /// Runs a pass on the main queue, now or after a delay. Tests replace it.
    typealias PassScheduling = @Sendable (Duration?, @escaping @MainActor @Sendable () -> Void) -> Void

    static let shared = TerminalOutputScheduler()

    let limits: Limits
    private let now: @Sendable () -> UInt64
    private let schedulePass: PassScheduling
    /// Leaf lock: never held while calling into a source.
    private let lock = NSLock()
    private var total = 0
    private var immediatePassScheduled = false
    private var deferredPassScheduled = false
    /// Lock-protected registry; passes work on a snapshot.
    private var registry: [WeakSource] = []
    /// Main thread only: consecutive passes a waiting tile got nothing.
    private var passesWaited: [ObjectIdentifier: Int] = [:]
    private var rotation = 0

    init(
        limits: Limits = Limits(),
        now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        schedulePass: @escaping PassScheduling = TerminalOutputScheduler.mainQueuePass,
    ) {
        self.limits = limits
        self.now = now
        self.schedulePass = schedulePass
    }

    static let mainQueuePass: PassScheduling = { delay, pass in
        let run: @Sendable () -> Void = { MainActor.assumeIsolated { pass() } }
        if let delay {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay.timeInterval, execute: run)
        } else {
            DispatchQueue.main.async(execute: run)
        }
    }

    var totalPending: Int {
        lock.withLock { total }
    }

    /// A stream stops reading above its own limit, or above the total unless it is the focused
    /// tile, which keeps its own reserve up to `streamPending`.
    func stopsReading(streamPending: Int, isFocused: Bool) -> Bool {
        streamPending > limits.streamPending || (!isFocused && totalPending > limits.totalPending)
    }

    /// Reading resumes at half the stream's limit, once the total is back under three quarters
    /// of its limit, or right away for the focused tile.
    func resumesReading(streamPending: Int, isFocused: Bool, totalPending: Int) -> Bool {
        streamPending <= limits.streamPending / 2 && (isFocused || totalPending <= limits.totalPending * 3 / 4)
    }

    /// Small output of the focused tile within the keystroke window after the user's input.
    func takesKeystrokePath(isFocused: Bool, streamPending: Int, keystrokeDeadline: UInt64) -> Bool {
        isFocused && streamPending <= limits.keystrokeOutput && now() < keystrokeDeadline
    }

    /// The end of the keystroke window for input made now.
    var keystrokeDeadline: UInt64 {
        now() + UInt64(limits.keystrokeWindow.nanoseconds)
    }

    /// Any thread: the source takes part in every pass until it is released.
    func register(_ source: TerminalOutputSource) {
        lock.withLock {
            registry.removeAll { $0.source == nil || $0.source === source }
            registry.append(WeakSource(source: source))
        }
    }

    /// The live sources, in registration order.
    var sources: [TerminalOutputSource] {
        lock.withLock {
            registry.removeAll { $0.source == nil }
            return registry.compactMap(\.source)
        }
    }

    /// Any thread: bytes entered or left a source's backlog.
    func adjustPending(by delta: Int) {
        lock.withLock { total = max(0, total + delta) }
    }

    /// Any thread: output waits. Focused output gets a pass right away; otherwise a pass
    /// already scheduled (immediate or deferred) takes it along.
    func requestPass(urgent: Bool) {
        let schedule: Bool = lock.withLock {
            if immediatePassScheduled || (deferredPassScheduled && !urgent) {
                return false
            }
            immediatePassScheduled = true
            return true
        }
        guard schedule else { return }
        schedulePass(nil) { [self] in
            lock.withLock { immediatePassScheduled = false }
            runPass()
        }
    }

    /// Any thread: the keystroke path. The source's small backlog reaches the main thread with
    /// the next main-queue turn, outside the pass order and its budget.
    func deliverImmediately(_ source: TerminalOutputSource) {
        schedulePass(nil) { [self] in
            var delivered = 0
            while delivered <= limits.keystrokeOutput, let bytes = source.deliverNextOutputUnit() {
                delivered += max(1, bytes)
            }
            source.rebalanceReading(totalPending: totalPending)
        }
    }

    private func scheduleDeferredPass() {
        let schedule: Bool = lock.withLock {
            guard !deferredPassScheduled, !immediatePassScheduled else { return false }
            deferredPassScheduled = true
            return true
        }
        guard schedule else { return }
        schedulePass(limits.backgroundYield) { [self] in
            lock.withLock { deferredPassScheduled = false }
            runPass()
        }
    }
}

extension TerminalOutputScheduler {
    struct WeakSource {
        weak var source: TerminalOutputSource?
    }

    private struct Candidate {
        let source: TerminalOutputSource
        let priority: TerminalOutputPriority
        let passesWaited: Int
        let pending: Int
        let turn: Int
    }

    /// Main thread: one pass within the budget, then the next one if output is left.
    @MainActor
    func runPass() {
        let live = sources
        let order = passOrder(live)
        let start = now()
        let budget = UInt64(limits.passBudget.nanoseconds)
        var served = Set<ObjectIdentifier>()
        var exhausted = false
        // One chunk per tile per round; a parser that fell behind meanwhile drops out.
        rounds: while !exhausted {
            var deliveredAny = false
            for candidate in order where candidate.source.outputPriority.acceptsOutput {
                guard candidate.source.deliverNextOutputUnit() != nil else { continue }
                deliveredAny = true
                served.insert(ObjectIdentifier(candidate.source))
                if now() &- start >= budget {
                    exhausted = true
                    continue rounds
                }
            }
            if !deliveredAny {
                break
            }
        }
        var waited: [ObjectIdentifier: Int] = [:]
        for candidate in order where candidate.source.hasPendingOutputEvents {
            let id = ObjectIdentifier(candidate.source)
            waited[id] = served.contains(id) ? 0 : candidate.passesWaited + 1
        }
        passesWaited = waited
        rotation &+= 1
        let total = totalPending
        for source in live {
            source.rebalanceReading(totalPending: total)
        }
        followUp(live)
    }

    /// Focused first, then the longest wait, then the largest backlog, then in turn.
    @MainActor
    private func passOrder(_ live: [TerminalOutputSource]) -> [Candidate] {
        let count = max(1, live.count)
        let candidates: [Candidate] = live.enumerated().compactMap { index, source in
            guard source.hasPendingOutputEvents else { return nil }
            let priority = source.outputPriority
            guard priority.acceptsOutput else { return nil }
            return Candidate(
                source: source, priority: priority,
                passesWaited: passesWaited[ObjectIdentifier(source)] ?? 0,
                pending: source.pendingOutputBytes, turn: (index - rotation % count + count) % count,
            )
        }
        return candidates.sorted { lhs, rhs in
            if lhs.priority.isFocused != rhs.priority.isFocused {
                return lhs.priority.isFocused
            }
            if lhs.passesWaited != rhs.passesWaited {
                return lhs.passesWaited > rhs.passesWaited
            }
            if lhs.pending != rhs.pending {
                return lhs.pending > rhs.pending
            }
            return lhs.turn < rhs.turn
        }
    }

    /// Output of the focused tile continues with the next main-queue turn; the rest yields
    /// briefly, so a flood of unfocused output leaves the main thread at least half of its time.
    /// Output a busy parser holds back is retried after the yield; its parser also wakes the
    /// scheduler once it caught up.
    @MainActor
    private func followUp(_ live: [TerminalOutputSource]) {
        var focusedWaits = false
        var anyWaits = false
        for source in live where source.hasPendingOutputEvents {
            anyWaits = true
            let priority = source.outputPriority
            focusedWaits = focusedWaits || (priority.isFocused && priority.acceptsOutput)
        }
        if focusedWaits {
            requestPass(urgent: true)
        } else if anyWaits {
            scheduleDeferredPass()
        }
    }
}

extension Duration {
    var nanoseconds: Int64 {
        let parts = components
        return parts.seconds * 1_000_000_000 + parts.attoseconds / 1_000_000_000
    }

    var timeInterval: TimeInterval {
        Double(nanoseconds) / 1_000_000_000
    }
}
