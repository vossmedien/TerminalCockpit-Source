import AppKit
import SwiftTerm

/// A rebuilt renderer takes the headless emulator's state instead of parsing the recorded output
/// again (TC#83): since TC#82 that emulator runs on the parse queue and has consumed every byte,
/// so a pooled tile shows its screen, scrollback, cursor and scroll position without the replay
/// overlay. The replay stays the way back and the fallback (see `TerminalRendererScreenCopy`).
extension CockpitTerminalView {
    /// Fills the renderer from the headless copy; false leaves it reset for the replay.
    func hydrateRendererFromHeadless(allowFallbackWhenReleased: Bool = false) -> Bool {
        guard let copy = captureHeadlessCopyForHydration(allowFallbackWhenReleased: allowFallbackWhenReleased),
              copy.columns == terminal.cols, copy.rows == terminal.rows else { return false }
        let trace = cachedModeTrace?.scan ?? TerminalRendererModeTrace.scan(outputTrace.bytes)
        if trace.needsReplay, !(allowFallbackWhenReleased && (isOutputTraceReleased || isOutputTraceTruncated)) {
            Self.logger.notice("renderer state lies outside the copied cells; replaying instead")
            return false
        }
        isFeedingReplay = true
        defer { isFeedingReplay = false }
        terminal.resetToInitialState()
        feed(byteArray: trace.modes[...])
        if allowFallbackWhenReleased, terminal.cols != copy.columns || terminal.rows != copy.rows {
            terminal.resize(cols: copy.columns, rows: copy.rows)
        }
        // Line feeds on the last row add exactly the lines the copy fills; the attribute last.
        let missing = copy.lines.count - TerminalRendererScreenCopy.lineCount(terminal)
        let growth = Array("\u{1B}[\(copy.rows);1H".utf8) + [UInt8](repeating: 0x0A, count: max(0, missing))
        feed(byteArray: (growth + TerminalAttributeSGR.bytes(for: copy.modes.attribute))[...])
        guard copy.apply(to: terminal) else {
            Self.logger.notice("renderer copy differs from the headless state; replaying instead")
            terminal.resetToInitialState()
            return false
        }
        // A recording that ends inside a sequence or character: the next chunk completes it.
        feed(byteArray: trace.pending[...])
        let bottom = copy.lines.count - copy.rows
        let row = rendererScrollAnchor.map { $0 - copy.linesTrimmed } ?? bottom
        scrollTo(row: min(max(row, 0), bottom))
        isOutputTraceReleased = false
        needsDisplay = true
        return true
    }

    private func captureHeadlessCopyForHydration(allowFallbackWhenReleased: Bool) -> TerminalRendererScreenCopy? {
        if allowFallbackWhenReleased, headlessNeedsFullReplay || !headlessPendingOutput.isEmpty {
            let pending = headlessPendingOutput.bytes
            resetHeadlessLag()
            matchHeadlessSize()
            if !pending.isEmpty {
                markHeadlessFeed(live: false)
                headless.feed(pending[...], suppressingReplies: true, generation: launchGeneration)
            }
        }
        guard engine.hydratesFromHeadless, !headlessNeedsFullReplay, headlessPendingOutput.isEmpty else {
            return nil
        }
        if allowFallbackWhenReleased {
            headlessSize = nil
        }
        matchHeadlessSize()
        let targetCols = terminal.cols
        let targetRows = terminal.rows
        return headless.read { headlessTerminal in
            if allowFallbackWhenReleased,
               headlessTerminal.cols != targetCols || headlessTerminal.rows != targetRows {
                headlessTerminal.resize(cols: targetCols, rows: targetRows)
            }
            return TerminalRendererScreenCopy(capturing: headlessTerminal)
        }
    }

    /// Remembers the line the user scrolled to as the renderer hides, numbered like the headless
    /// emulator's lines, which stay valid while the renderer is pooled. Nil means the bottom.
    func noteRendererScrollAnchor() {
        rendererScrollAnchor = nil
        guard engine.hydratesFromHeadless, !isRendererReplayInProgress, !terminal.isCurrentBufferAlternate else {
            return
        }
        let offset = TerminalRendererScreenCopy.lineCount(terminal) - terminal.rows - terminal.buffer.yDisp
        guard offset > 0 else { return }
        rendererScrollAnchor = headless.read { copy in
            copy.buffer.totalLinesTrimmed + TerminalRendererScreenCopy.lineCount(copy) - copy.rows - offset
        }
    }

    /// Counts a renderer rebuilt from scratch, in the tile and in the Performance log.
    func noteRendererRebuild(_ path: TerminalRendererReveal.Path) {
        rendererPark.rebuilds += 1
        rendererReveal?.path = path
        TerminalRendererMetrics.noteRebuild(path)
    }

    /// The renderer holds the complete screen again; logs the reveal once.
    func noteRendererRevealComplete() {
        guard let reveal = rendererReveal else { return }
        rendererReveal = nil
        TerminalRendererMetrics.noteRevealed(reveal)
    }
}
