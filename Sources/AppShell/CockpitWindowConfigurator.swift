import AppKit
import DesignSystem
import SwiftUI

struct CockpitWindowConfigurator: NSViewRepresentable {
    let restoredFrame: CGRect?
    let onFrameChange: (CGRect) -> Void
    let onWindowClose: () -> Void

    func makeNSView(context _: Context) -> NSView {
        let view = WindowConfigurationView()
        view.restoredFrame = restoredFrame
        view.onFrameChange = onFrameChange
        view.onWindowClose = onWindowClose
        return view
    }

    func updateNSView(_ view: NSView, context _: Context) {
        guard let view = view as? WindowConfigurationView else { return }
        view.restoredFrame = restoredFrame
        view.onFrameChange = onFrameChange
        view.onWindowClose = onWindowClose
        view.applyRestoredFrameIfNeeded()
    }
}

private final class WindowConfigurationView: NSView {
    var restoredFrame: CGRect?
    var onFrameChange: ((CGRect) -> Void)?
    var onWindowClose: (() -> Void)?
    private weak var observedWindow: NSWindow?
    private var didApplyRestoredFrame = false
    private var didReportWindowClose = false

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        configure(window)
        observe(window)
        applyRestoredFrameIfNeeded()
    }

    func applyRestoredFrameIfNeeded() {
        guard !didApplyRestoredFrame,
              let window,
              let restoredFrame,
              restoredFrame.width >= CockpitLayout.minimumWindowWidth,
              restoredFrame.height >= CockpitLayout.minimumWindowHeight,
              NSScreen.screens.contains(where: { $0.visibleFrame.intersects(restoredFrame) })
        else { return }
        didApplyRestoredFrame = true
        window.setFrame(restoredFrame, display: true)
    }
}

private extension WindowConfigurationView {
    func configure(_ window: NSWindow) {
        window.minSize = NSSize(
            width: CockpitLayout.minimumWindowWidth,
            height: CockpitLayout.minimumWindowHeight,
        )
        window.tabbingMode = .preferred
        window.collectionBehavior.insert(.fullScreenPrimary)
        CockpitWindowChrome.apply(to: window)
        window.toolbar?.allowsUserCustomization = true
        window.toolbar?.autosavesConfiguration = true
    }

    func observe(_ window: NSWindow) {
        guard observedWindow == nil else { return }
        observedWindow = window
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(frameDidChange),
                name: name,
                object: window,
            )
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillClose),
            name: NSWindow.willCloseNotification,
            object: window,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(displayConfigurationDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil,
        )
    }

    @objc func frameDidChange() {
        guard let window else { return }
        onFrameChange?(window.frame)
    }

    @objc func windowWillClose() {
        guard !didReportWindowClose else { return }
        didReportWindowClose = true
        onWindowClose?()
    }

    @objc func displayConfigurationDidChange() {
        guard let window,
              let recovered = VisibleWindowFrameRecovery.recoveredFrame(
                  window.frame,
                  visibleFrames: NSScreen.screens.map(\.visibleFrame),
              )
        else { return }
        window.setFrame(recovered, display: true, animate: false)
        onFrameChange?(recovered)
    }
}

/// The titlebar look of a cockpit window, kept free to drag the window by (TC#108).
enum CockpitWindowChrome {
    @MainActor
    static func apply(to window: NSWindow) {
        window.isOpaque = true
        // The Signal ground, so the panes show no system grey.
        window.backgroundColor = NSColor(CockpitSignal.ink)
        // The titlebar stays opaque and shows AppKit's own titlebar material, a shade off Ink. Neither way
        // of putting Ink into the titlebar keeps the window movable: a SwiftUI `.toolbarBackground` hosts a
        // view across the whole titlebar, and with a transparent titlebar AppKit counts the content drawn
        // right under the toolbar as covering the drag area.
        window.titlebarAppearsTransparent = false
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .automatic
    }
}

enum VisibleWindowFrameRecovery {
    static func recoveredFrame(_ frame: CGRect, visibleFrames: [CGRect]) -> CGRect? {
        guard !visibleFrames.isEmpty else { return nil }
        let reachableArea = visibleFrames.map { $0.intersection(frame) }
            .map { max(0, $0.width) * max(0, $0.height) }
            .max() ?? 0
        guard reachableArea < 80 * 80 else { return nil }

        let target = visibleFrames[0]
        let width = min(max(frame.width, CockpitLayout.minimumWindowWidth), target.width)
        let height = min(max(frame.height, CockpitLayout.minimumWindowHeight), target.height)
        return CGRect(
            x: target.midX - width / 2,
            y: target.midY - height / 2,
            width: width,
            height: height,
        )
    }
}
