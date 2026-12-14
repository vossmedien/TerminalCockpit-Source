import AppKit
import TerminalHostProtocol

/// The tile's side of reattaching off the main actor (TC#84). The stream exists (and buffers
/// input) at once; the attach queue connects it. Its replay reaches the headless emulator on
/// the parse queue, never the renderer: a hidden tile builds its renderer when it is shown
/// (`beginRendererReplay(hydrating:)`), a shown one is filled from the headless state as soon
/// as the parse queue has consumed the replay.
extension CockpitTerminalView {
    func attachHostStreamInBackground(
        _ attachment: HostStream.Attachment, queue: TerminalAttachQueue,
        exit: @escaping @MainActor (Int32) -> Void,
    ) {
        let size = (terminal.cols, terminal.rows)
        let stream = HostStream(
            output: { [weak self] bytes in self?.dataReceived(slice: bytes[...]) },
            replay: { [weak self] bytes in self?.ingestHostReplay(bytes) },
            exit: { status in exit(status) },
        )
        hostStream = stream
        hostStreamSize = size
        var sized = attachment
        sized.size = size
        let attachment = sized
        let isVisible: @MainActor () -> Bool = { [weak self] in self?.isRendererActive ?? false }
        queue.enqueue(label: attachment.key, isVisible: isVisible, work: {
            do {
                try stream.connect(attachment)
            } catch {
                TerminalHostClient.logger
                    .error("background attach failed: \(String(describing: error), privacy: .public)")
                stream.failAttachment()
            }
        })
    }

    /// A screen read waits for the parse queue; fed in slices of this size it waits for one
    /// slice at most, not for a whole 2 MiB replay.
    static let replayIngestChunk = 64 * 1024

    /// Records the replay and hands it to the headless emulator slice by slice; nothing here
    /// parses it. The stream holds live output back until the last slice is queued.
    func ingestHostReplay(_ bytes: [UInt8]) {
        guard let stream = hostStream else { return }
        ingestReplay(
            bytes, isCurrent: { [weak self] in self?.hostStream === stream }, queued: { stream.releaseReplay() },
        )
    }

    /// `queued` runs once the last slice is queued, before any live output may follow; never when the
    /// tile started anew or `isCurrent` ended meanwhile.
    func ingestReplay(
        _ bytes: [UInt8], isCurrent: @escaping @MainActor () -> Bool, queued: @escaping @MainActor () -> Void,
    ) {
        guard !bytes.isEmpty else { return queued() }
        TerminalAttachMetrics.noteReplay(bytes: bytes.count)
        outputTrace.append(bytes[...])
        rendererPendingOutput = BoundedTerminalTrace(capacity: outputTrace.capacity)
        rendererNeedsFullReplay = true
        feedReplay(ReplayFeed(
            bytes: bytes, generation: launchGeneration, isCurrent: isCurrent, queued: queued,
        ), from: 0)
    }

    private struct ReplayFeed: Sendable {
        let bytes: [UInt8]
        let generation: Int
        let isCurrent: @MainActor () -> Bool
        let queued: @MainActor () -> Void
    }

    private func feedReplay(_ feed: ReplayFeed, from offset: Int) {
        guard feed.isCurrent(), launchGeneration == feed.generation else { return }
        let bytes = feed.bytes
        if isRendererActive, !isRendererReplayInProgress {
            // Shown before or during the replay: the renderer waits for the complete headless
            // state, and the headless emulator stays current instead of lagging a live renderer.
            rendererNeedsFullReplay = true
            holdRendererForHeadless()
        }
        let end = min(offset + Self.replayIngestChunk, bytes.count)
        isFeedingReplay = true
        feedHeadless(bytes[offset ..< end])
        isFeedingReplay = false
        meterHeadlessParse(end - offset, queued: engine.parsesInBackground)
        let tile = WeakTile(self)
        guard end < bytes.count else {
            feed.queued()
            noteOutputActivity()
            guard isRendererReplayInProgress else { return }
            let replayGeneration = rendererReplayGeneration
            headless.perform { _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { tile.view?.showHeldRenderer(generation: replayGeneration) }
                }
            }
            return
        }
        headless.perform { _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { tile.view?.feedReplay(feed, from: end) }
            }
        }
    }

    private func holdRendererForHeadless() {
        cancelRendererReplay()
        isRendererReplayInProgress = true
        showRendererReplayOverlay()
        disableMetalRenderer()
    }

    /// The parse queue consumed the replay: the renderer copies the headless state (TC#83) or,
    /// where it cannot, replays the recorded output in slices.
    private func showHeldRenderer(generation: Int) {
        guard isRendererActive, isRendererReplayInProgress, rendererReplayGeneration == generation else { return }
        rendererReveal = TerminalRendererReveal(startedAt: .now)
        beginRendererReplay(hydrating: true)
    }
}

/// Carries a tile across the parse queue without letting that queue use it.
private final class WeakTile: @unchecked Sendable {
    @MainActor weak var view: CockpitTerminalView?

    @MainActor
    init(_ view: CockpitTerminalView) {
        self.view = view
    }
}
