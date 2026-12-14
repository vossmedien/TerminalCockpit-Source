import Foundation

/// Which hidden renderers stay intact past the pool delay (TC#83, after Orca's parking: hidden
/// terminals park after 30 s, the most recent ones stay warm for 5 minutes). The most recently
/// hidden renderers form the warm set, `rendererWarmCount` of the tile's engine options deep and
/// each for at most `warmLimit`; every other hidden renderer is pooled once its delay has passed.
/// A pooled renderer leaves the list, so the warm set never counts one without a screen.
@MainActor
final class TerminalRendererParking {
    static let shared = TerminalRendererParking()

    let warmLimit: Duration
    /// Most recently hidden first.
    private var hidden: [Entry] = []

    private struct Entry {
        weak var view: CockpitTerminalView?
        let since: ContinuousClock.Instant
    }

    init(warmLimit: Duration = .seconds(300)) {
        self.warmLimit = warmLimit
    }

    var hiddenCount: Int {
        hidden.count { $0.view != nil }
    }

    func noteHidden(_ view: CockpitTerminalView, at now: ContinuousClock.Instant) {
        remove(view)
        hidden.insert(Entry(view: view, since: now), at: 0)
        // A renderer pushed out of its warm set parks now if its own delay has already passed.
        let pushedOut = hidden.indices.compactMap { index in
            hidden[index].view.flatMap { index >= $0.engine.rendererWarmCount ? $0 : nil }
        }
        pushedOut.forEach { $0.parkIfDue() }
    }

    func remove(_ view: CockpitTerminalView) {
        hidden.removeAll { $0.view == nil || $0.view === view }
    }

    /// How much longer `view` stays warm; nil when it is outside its warm set or its time is up.
    func warmRemaining(for view: CockpitTerminalView, at now: ContinuousClock.Instant) -> Duration? {
        guard let index = hidden.firstIndex(where: { $0.view === view }),
              index < view.engine.rendererWarmCount else { return nil }
        let remaining = warmLimit - (now - hidden[index].since)
        return remaining > .zero ? remaining : nil
    }
}

/// A tile's pool and reveal state, kept in one stored property of the view.
struct TerminalRendererParkState {
    var poolTask: Task<Void, Never>?
    var isPooled = false
    var hiddenAt: ContinuousClock.Instant?
    /// Headless line number of the top visible line when the user had scrolled up before hiding.
    var scrollAnchor: Int?
    var reveal: TerminalRendererReveal?
    /// Rebuilds of this renderer's screen from scratch (pooled or overflowed while hidden).
    var rebuilds = 0
    /// Incremental mode trace maintained while parked so `outputTrace` can be released safely.
    var cachedModeTrace: TerminalRendererModeTraceAccumulator?
    var isOutputTraceReleased = false
    var isOutputTraceTruncated = false
    var replaySkipUntilOffset: UInt64?
}

extension CockpitTerminalView {
    var rendererPoolTask: Task<Void, Never>? {
        get { rendererPark.poolTask }
        set { rendererPark.poolTask = newValue }
    }

    var isRendererPooled: Bool {
        get { rendererPark.isPooled }
        set { rendererPark.isPooled = newValue }
    }

    var rendererHiddenAt: ContinuousClock.Instant? {
        get { rendererPark.hiddenAt }
        set { rendererPark.hiddenAt = newValue }
    }

    var rendererScrollAnchor: Int? {
        get { rendererPark.scrollAnchor }
        set { rendererPark.scrollAnchor = newValue }
    }

    var rendererReveal: TerminalRendererReveal? {
        get { rendererPark.reveal }
        set { rendererPark.reveal = newValue }
    }

    var rendererRebuildCount: Int {
        rendererPark.rebuilds
    }

    var cachedModeTrace: TerminalRendererModeTraceAccumulator? {
        get { rendererPark.cachedModeTrace }
        set { rendererPark.cachedModeTrace = newValue }
    }

    var isOutputTraceReleased: Bool {
        get { rendererPark.isOutputTraceReleased }
        set { rendererPark.isOutputTraceReleased = newValue }
    }

    var isOutputTraceTruncated: Bool {
        get { rendererPark.isOutputTraceTruncated }
        set { rendererPark.isOutputTraceTruncated = newValue }
    }

    var replaySkipUntilOffset: UInt64? {
        get { rendererPark.replaySkipUntilOffset }
        set { rendererPark.replaySkipUntilOffset = newValue }
    }
}

extension CockpitTerminalView {
    func scheduleRendererPooling() {
        cancelRendererPooling()
        guard let delay = engine.rendererPoolDelay else { return }
        let now = ContinuousClock.now
        rendererHiddenAt = now
        wakeForParking(after: delay)
        rendererParking.noteHidden(self, at: now)
    }

    func cancelRendererPooling() {
        rendererPoolTask?.cancel()
        rendererPoolTask = nil
        rendererHiddenAt = nil
        isRendererPooled = false
        rendererParking.remove(self)
    }

    /// Pools the hidden renderer once its delay has passed, unless it is still warm; then it
    /// looks again when its warm time ends or a newer hidden tile pushes it out.
    func parkIfDue() {
        guard !isRendererActive, !isRendererPooled, let hiddenAt = rendererHiddenAt,
              let delay = engine.rendererPoolDelay else { return }
        let now = ContinuousClock.now
        let due = hiddenAt + delay
        guard now >= due else {
            if rendererPoolTask == nil {
                wakeForParking(after: due - now)
            }
            return
        }
        if let warm = rendererParking.warmRemaining(for: self, at: now) {
            wakeForParking(after: warm)
            return
        }
        poolHiddenRenderer()
    }

    /// A long hidden renderer drops its screen, scrollback and queued output; showing it again
    /// copies the headless emulator's state (or replays `outputTrace` where that cannot be
    /// copied). Input encoding never reads a hidden renderer, and the headless emulator keeps
    /// the tile's state, signals and replies meanwhile.
    func poolHiddenRenderer() {
        rendererPoolTask?.cancel()
        rendererPoolTask = nil
        guard !isRendererActive else { return }
        rendererParking.remove(self)
        rendererPendingOutput = BoundedTerminalTrace(capacity: outputTrace.capacity)
        rendererReplayCatchUp = BoundedTerminalTrace(capacity: outputTrace.capacity)
        rendererNeedsFullReplay = true
        let modeTrace = cachedModeTrace ?? TerminalRendererModeTraceAccumulator(scanning: outputTrace.bytes)
        cachedModeTrace = modeTrace
        let shouldReleaseOutputTrace = hostStream?.canReconnectLocally == true
            && hostStream?.isRunning == true
            && engine.hydratesFromHeadless
            && !terminal.isCurrentBufferAlternate
            && !modeTrace.needsReplay
        terminal.resetToInitialState()
        if shouldReleaseOutputTrace {
            outputTrace = TerminalReplayTrace(capacity: outputTrace.capacity)
            isOutputTraceReleased = true
            isOutputTraceTruncated = true
        }
        isRendererPooled = true
        TerminalRendererMetrics.notePark(hiddenFor: rendererHiddenAt.map { ContinuousClock.now - $0 })
    }

    private func wakeForParking(after delay: Duration) {
        rendererPoolTask?.cancel()
        rendererPoolTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            rendererPoolTask = nil
            parkIfDue()
        }
    }
}
