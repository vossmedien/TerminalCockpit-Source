import AppKit
import MetalKit

extension CockpitTerminalView {
    /// A scroll gesture sends ~120 wheel events/s and each hit test walks the window's whole view
    /// tree (1711 Time Profiler: ~200 ms of one scroll burst). The terminal found is reused for
    /// 100 ms while the pointer stays put; a grid scrolling under it is found again after that.
    static func noteScrollWheel(_ event: NSEvent, now: ContinuousClock.Instant = .now) {
        guard event.type == .scrollWheel, event.scrollingDeltaY != 0, let window = event.window else { return }
        let location = event.locationInWindow
        if let last = lastScrollTarget, last.reusable(window: ObjectIdentifier(window), location: location, now: now) {
            last.terminal?.metalFramePacer?.noteScrollInteraction(now: now)
            return
        }
        let terminal = scrollTarget(in: window, at: location)
        lastScrollTarget = ScrollTargetLookup(
            window: ObjectIdentifier(window), location: location, foundAt: now, terminal: terminal,
        )
        terminal?.metalFramePacer?.noteScrollInteraction(now: now)
    }

    static var lastScrollTarget: ScrollTargetLookup?

    struct ScrollTargetLookup {
        let window: ObjectIdentifier
        let location: NSPoint
        let foundAt: ContinuousClock.Instant
        weak var terminal: CockpitTerminalView?

        func reusable(window: ObjectIdentifier, location: NSPoint, now: ContinuousClock.Instant) -> Bool {
            self.window == window && now < foundAt + .milliseconds(100)
                && abs(self.location.x - location.x) < 24 && abs(self.location.y - location.y) < 24
        }
    }

    /// AppKit hit testing selects the actual terminal under the pointer, including its Metal
    /// child. Its point is in the root's superview coordinates, not the root's own coordinates.
    static func scrollTarget(in window: NSWindow?, at location: NSPoint) -> CockpitTerminalView? {
        guard let root = window?.contentView,
              root.visibleRect.contains(root.convert(location, from: nil)) else { return nil }
        let point = root.superview?.convert(location, from: nil) ?? location
        var hit = root.hitTest(point)
        while let view = hit {
            if let terminal = view as? CockpitTerminalView {
                return terminal
            }
            hit = view.superview
        }
        return nil
    }

    /// Pace drawing only. SwiftTerm still parses every byte and handles replies and keys immediately.
    func configureMetalFramePacing() {
        guard isUsingMetalRenderer, let view = subviews.compactMap({ $0 as? MTKView }).first else {
            metalFramePacer?.detach()
            metalFramePacer = nil
            return
        }
        guard metalFramePacer?.owns(view) != true else { return }
        metalFramePacer?.detach()
        metalFramePacer = nil
        guard let renderer = view.delegate, view.window != nil else { return }
        let pacer = TerminalMetalFramePacer(view: view, renderer: renderer)
        metalFramePacer = pacer
        view.delegate = pacer
        view.setNeedsDisplay(view.bounds)
    }
}

/// Coalesces busy terminal output without changing parsing or input. Background windows and
/// terminals scrolled out of their scroll view update at a lower rate; activating the app requests
/// an immediate fresh frame, and the next output after scrolling back in draws at the active rate.
@MainActor
final class TerminalMetalFramePacer: NSObject, MTKViewDelegate {
    private weak var view: MTKView?
    private weak var window: NSWindow?
    private let renderer: any MTKViewDelegate
    private let isApplicationActive: @MainActor () -> Bool
    private let wasPaused: Bool
    private let usedSetNeedsDisplay: Bool
    private var windowWasDrawable = false
    private var lastFrame: ContinuousClock.Instant?
    private var pendingDeadline: ContinuousClock.Instant?
    private var pendingDraw: Task<Void, Never>?
    private var interactiveScrollUntil: ContinuousClock.Instant? // scrolling or typing
    var inputLatency = TerminalInputLatencyProbe()
    // A full-window terminal redraw is expensive at native display scale; ordinary output
    // stays at 20 Hz to leave CPU for the original CLI and its child processes.
    private static let activeFrameInterval: Duration = .seconds(1.0 / 20.0)
    private static let scrollFrameInterval: Duration = .seconds(1.0 / 60.0)
    private static let backgroundFrameInterval: Duration = .seconds(2)

    /// A grid keeps a terminal attached just past the viewport edge; clipped, it is not seen.
    /// AppKit reports a fully clipped view's visible rect outside its bounds, not as empty.
    func frameInterval(for view: MTKView, now: ContinuousClock.Instant = .now) -> Duration {
        guard isApplicationActive(), view.visibleRect.intersects(view.bounds) else {
            return Self.backgroundFrameInterval
        }
        return interactiveScrollUntil.map { now < $0 } == true ? Self.scrollFrameInterval : Self.activeFrameInterval
    }

    /// Wheel and trackpad momentum events keep only this terminal responsive. Ordinary output
    /// returns to 20 Hz after the last event; hidden terminals retain their background cadence.
    func noteScrollInteraction(now: ContinuousClock.Instant = .now) {
        extendInteraction(until: now.advanced(by: .milliseconds(150)))
    }

    /// A key in this terminal: its echo and the CLI's redraw draw at 60 Hz instead of waiting for
    /// the next 20 Hz slot (up to 50 ms on top of the echo). Only the typed terminal, and only for
    /// as long as an echo plausibly follows; peers keep their output cadence.
    func noteTypingInteraction(now: ContinuousClock.Instant = .now) {
        extendInteraction(until: now.advanced(by: .milliseconds(500)))
    }

    private func extendInteraction(until deadline: ContinuousClock.Instant) {
        if interactiveScrollUntil.map({ $0 < deadline }) != false {
            interactiveScrollUntil = deadline
        }
    }

    init(
        view: MTKView, renderer: any MTKViewDelegate,
        isApplicationActive: @escaping @MainActor () -> Bool = { NSApplication.shared.isActive },
    ) {
        self.view = view
        window = view.window
        self.renderer = renderer
        self.isApplicationActive = isApplicationActive
        wasPaused = view.isPaused
        usedSetNeedsDisplay = view.enableSetNeedsDisplay
        super.init()
        // Keep SwiftTerm's event-driven mode. Continuous dirty output is coalesced below.
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        guard let window else { return }
        windowWasDrawable = Self.allowsDrawing(window)
        for name in [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
        ] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowVisibilityChanged(_:)), name: name, object: window,
            )
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowBecameKey(_:)),
            name: NSWindow.didBecomeKeyNotification, object: window,
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(applicationBecameActive(_:)),
            name: NSApplication.didBecomeActiveNotification, object: NSApplication.shared,
        )
    }

    deinit {
        pendingDraw?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    func owns(_ view: MTKView) -> Bool {
        self.view === view && view.delegate === self && window != nil && view.window === window
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        guard owns(view) else { return }
        cancelPendingDraw()
        renderer.mtkView(view, drawableSizeWillChange: size)
    }

    func draw(in view: MTKView) {
        guard mayDraw(in: view) else { cancelPendingDraw(); return }
        let now = ContinuousClock.now
        // The interval is evaluated per request: a terminal scrolled back into view or a window
        // brought forward draws at the active rate without waiting out a slower deadline.
        if let lastFrame {
            let next = lastFrame.advanced(by: frameInterval(for: view, now: now))
            if now < next {
                deferDraw(in: view, until: next)
                return
            }
        }
        pendingDraw?.cancel()
        pendingDraw = nil
        pendingDeadline = nil
        lastFrame = now
        renderer.draw(in: view)
        noteFrameForInputLatency()
    }

    private func deferDraw(in view: MTKView, until deadline: ContinuousClock.Instant) {
        if let pendingDeadline, pendingDeadline <= deadline {
            return
        }
        pendingDraw?.cancel()
        pendingDeadline = deadline
        // MTKView consumes the dirty request even when its delegate skips a draw. Schedule one
        // replacement so the final update is displayed even if the output burst ends here.
        pendingDraw = Task { @MainActor [weak self, weak view] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled, let self else { return }
            pendingDraw = nil
            pendingDeadline = nil
            guard let view, mayDraw(in: view) else { lastFrame = nil; return }
            view.setNeedsDisplay(view.bounds)
        }
    }

    private func cancelPendingDraw() {
        pendingDraw?.cancel()
        pendingDraw = nil
        pendingDeadline = nil
        lastFrame = nil
    }

    private static func allowsDrawing(_ window: NSWindow) -> Bool {
        !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    private func mayDraw(in view: MTKView) -> Bool {
        guard let window, owns(view) else { return false }
        windowWasDrawable = Self.allowsDrawing(window)
        return windowWasDrawable
    }

    @objc private func windowVisibilityChanged(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window,
              let view, owns(view) else { return }
        let drawable = Self.allowsDrawing(window)
        let resumed = drawable && !windowWasDrawable
        windowWasDrawable = drawable
        guard drawable else { cancelPendingDraw(); return }
        guard resumed else { return }
        requestFreshDraw(in: view)
    }

    @objc private func windowBecameKey(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window, let view else { return }
        requestFreshDraw(in: view)
    }

    @objc private func applicationBecameActive(_ notification: Notification) {
        guard notification.object as? NSApplication === NSApplication.shared, let view else { return }
        requestFreshDraw(in: view)
    }

    private func requestFreshDraw(in view: MTKView) {
        guard mayDraw(in: view) else { return }
        cancelPendingDraw()
        view.setNeedsDisplay(view.bounds)
    }

    func detach() {
        cancelPendingDraw()
        interactiveScrollUntil = nil
        if let view {
            if view.delegate === self {
                view.delegate = renderer
            }
            view.enableSetNeedsDisplay = usedSetNeedsDisplay
            view.isPaused = wasPaused
        }
        view = nil
        window = nil
    }
}
