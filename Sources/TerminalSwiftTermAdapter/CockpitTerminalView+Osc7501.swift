import Foundation
import SwiftTerm

/// `OSC 7501` program status of the tile's CLI (TC#80, ADR 0060); see `TerminalOsc7501Tap`.
extension CockpitTerminalView {
    func setProgramStatusHandler(_ handler: (@MainActor (String) -> Void)?) {
        if let tap = programStatusTap {
            tap.handler = handler
            return
        }
        guard let handler else { return }
        let tap = TerminalOsc7501Tap { [weak self] payload, generation in
            guard let self, generation == launchGeneration else { return }
            programStatusTap?.handler?(payload)
        }
        tap.handler = handler
        programStatusTap = tap
        headless.perform { $0.registerOscHandler(code: TerminalOsc7501Tap.code, handler: tap.headlessReceived) }
        terminal.registerOscHandler(code: TerminalOsc7501Tap.code) { [weak self] data in
            MainActor.assumeIsolated { self?.rendererReceivedProgramStatus(data) }
        }
    }

    /// Marks the bytes fed to the headless emulator next as live output or as output fed again, and
    /// orders them after the renderer reports so far. The mark travels through the parse queue with
    /// the bytes; it is sent only when it changes.
    func markHeadlessFeed(live: Bool) {
        guard let tap = programStatusTap else { return }
        let mark = TerminalOsc7501Tap.FeedMark(live: live, generation: launchGeneration, epoch: tap.rendererEpoch)
        guard tap.sentMark != mark else { return }
        tap.sentMark = mark
        headless.perform { _ in tap.setParseMark(mark) }
    }

    /// The renderer reports only while it is the one emulator parsing live output.
    private func rendererReceivedProgramStatus(_ data: ArraySlice<UInt8>) {
        guard headlessLagsRenderer, !isFeedingReplay, let payload = TerminalOsc7501Tap.payload(data) else { return }
        programStatusTap?.rendererReceived(payload)
    }
}
