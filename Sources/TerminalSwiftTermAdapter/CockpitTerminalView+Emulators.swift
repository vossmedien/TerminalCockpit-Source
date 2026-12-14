import Foundation
import SwiftTerm

/// The two emulators of a tile (ADR 0038, Stufe 5). The headless one holds a hidden tile's
/// screen and answers its queries; the view's own drives drawing and input encoding. The
/// engine options decide where the headless one parses, whether a live renderer is the only
/// one that parses, and whether a long hidden renderer gives up its screen.
extension CockpitTerminalView {
    /// Overflow is not lost: the headless emulator is then rebuilt from `outputTrace`.
    static let headlessPendingCapacity = 512 * 1024

    /// True while single-emulator mode leaves the parsing to the live renderer.
    var headlessLagsRenderer: Bool {
        engine.usesSingleEmulator && isRendererActive && !isRendererReplayInProgress
    }

    /// Main-actor access for tests and diagnostics; nil while a parse queue owns the emulator.
    var snapshotTerminal: Terminal? {
        headlessLagsRenderer ? terminal : headless.mainActorTerminal
    }

    var currentViewportTerminal: Terminal? {
        isRendererActive && !isRendererReplayInProgress ? terminal : snapshotTerminal
    }

    /// The headless copy reads a background tile's screen, so it keeps the size the program draws
    /// for (the view's terminal sets the pty's size). At a fixed 120 × 40 a Claude dialog drawn for
    /// a larger tile came out cut and wrapped, and was found only once the tile was shown (FillIt,
    /// 30.09.2026).
    func matchHeadlessSize() {
        guard let own = terminal else { return }
        let size = (columns: own.cols, rows: own.rows)
        guard headlessSize.map({ $0 != size }) ?? true else { return }
        headlessSize = size
        headless.perform { copy in
            guard copy.cols != size.columns || copy.rows != size.rows else { return }
            copy.resize(cols: size.columns, rows: size.rows)
        }
    }

    /// Runs `body` with the emulator that has consumed every byte.
    func withStateTerminal<Value>(_ body: (Terminal) -> Value) -> Value {
        headlessLagsRenderer ? body(terminal) : headless.read(body)
    }

    /// The emulator whose screen the user sees: the live renderer, else the headless one.
    func withViewportTerminal<Value>(_ body: (Terminal) -> Value) -> Value {
        isRendererActive && !isRendererReplayInProgress ? body(terminal) : withStateTerminal(body)
    }

    func feedHeadless(_ slice: ArraySlice<UInt8>) {
        TerminalFeedMeter.add(slice.count)
        guard !headlessLagsRenderer else {
            queueHeadlessOutput(slice)
            return
        }
        matchHeadlessSize()
        let rendererAnswers = isRendererActive && !isRendererReplayInProgress
        markHeadlessFeed(live: !isFeedingReplay)
        headless.feed(slice, suppressingReplies: isFeedingReplay || rendererAnswers, generation: launchGeneration)
    }

    private func queueHeadlessOutput(_ slice: ArraySlice<UInt8>) {
        guard !slice.isEmpty, !headlessNeedsFullReplay else { return }
        guard headlessPendingOutput.count + slice.count <= headlessPendingOutput.capacity else {
            if isOutputTraceReleased {
                let pending = headlessPendingOutput.bytes
                resetHeadlessLag()
                matchHeadlessSize()
                markHeadlessFeed(live: false)
                if !pending.isEmpty {
                    headless.feed(pending[...], suppressingReplies: true, generation: launchGeneration)
                }
                headless.feed(slice, suppressingReplies: true, generation: launchGeneration)
                return
            }
            headlessNeedsFullReplay = true
            headlessPendingOutput = BoundedTerminalTrace(capacity: Self.headlessPendingCapacity)
            return
        }
        headlessPendingOutput.append(slice)
    }

    /// Called whenever the renderer stops being live, before anything reads the headless one.
    /// The renderer already answered these bytes' queries, so the catch-up stays silent.
    func catchUpHeadlessIfBehind() {
        guard !headlessLagsRenderer else { return }
        guard headlessNeedsFullReplay || !headlessPendingOutput.isEmpty else {
            // A resize flushed the output already; the size change itself is still owed.
            matchHeadlessSize()
            return
        }
        let rebuild = headlessNeedsFullReplay || headlessPendingOutput.didDiscardBytes
        if rebuild, isOutputTraceReleased {
            let pending = headlessPendingOutput.bytes
            resetHeadlessLag()
            matchHeadlessSize()
            if !pending.isEmpty {
                markHeadlessFeed(live: false)
                headless.feed(pending[...], suppressingReplies: true, generation: launchGeneration)
            }
            return
        }
        let bytes = rebuild ? outputTrace.bytes : headlessPendingOutput.bytes
        resetHeadlessLag()
        matchHeadlessSize()
        if rebuild {
            headless.reset(scrollback: scrollbackLines)
        }
        markHeadlessFeed(live: false)
        headless.feed(bytes[...], suppressingReplies: true, generation: launchGeneration)
    }

    /// Output a lagging headless copy has not parsed was drawn for the current size; it is
    /// parsed at that size before the renderer changes it. After an overflow the rebuild from
    /// the recorded output runs at the final size, like the hidden renderer's own rebuild.
    func flushHeadlessBeforeResize() {
        guard headlessLagsRenderer, !headlessNeedsFullReplay, !headlessPendingOutput.isEmpty else { return }
        let bytes = headlessPendingOutput.bytes
        resetHeadlessLag()
        matchHeadlessSize()
        markHeadlessFeed(live: false)
        headless.feed(bytes[...], suppressingReplies: true, generation: launchGeneration)
    }

    func resetHeadlessLag() {
        headlessPendingOutput = BoundedTerminalTrace(capacity: Self.headlessPendingCapacity)
        headlessNeedsFullReplay = false
    }
}
