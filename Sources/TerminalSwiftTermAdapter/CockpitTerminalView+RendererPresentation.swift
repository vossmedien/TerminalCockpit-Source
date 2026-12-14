import AppKit
import OSLog
import SwiftTerm

extension CockpitTerminalView {
    /// Keep partial emulator catch-up out of the visible terminal. This is a presentation mask,
    /// not a cached terminal image or a second terminal; input and the native process stay intact.
    func showRendererReplayOverlay() {
        guard rendererReplayOverlay == nil else { return }
        let cover = NSView(frame: bounds)
        cover.autoresizingMask = [.width, .height]
        cover.wantsLayer = true
        cover.layer?.backgroundColor = nativeBackgroundColor.cgColor
        let label = NSTextField(labelWithString: String(localized: "Terminal wird aktualisiert …"))
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        cover.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: cover.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: cover.centerYAnchor),
        ])
        addSubview(cover, positioned: .above, relativeTo: nil)
        rendererReplayOverlay = cover
    }

    func removeRendererReplayOverlay() {
        rendererReplayOverlay?.removeFromSuperview()
        rendererReplayOverlay = nil
    }

    func disableMetalRenderer() {
        metalFramePacer?.detach()
        metalFramePacer = nil
        didAttemptMetal = false
        guard isUsingMetalRenderer else { return }
        do {
            try setUseMetal(false)
        } catch {
            Self.logger.notice("Metal renderer could not be detached cleanly: \(error)")
        }
    }

    func activateMetalRenderer() {
        defer { configureMetalFramePacing() }
        guard window != nil, isRendererActive, !isRendererReplayInProgress, !didAttemptMetal else { return }
        didAttemptMetal = true

        do {
            // Codex redraws most rows during long output; aggregate those cells once per frame.
            metalBufferingMode = .perFrameAggregated
            try setUseMetal(true)
        } catch {
            Self.logger.notice("Metal renderer unavailable; using Core Graphics: \(error)")
        }
    }
}
