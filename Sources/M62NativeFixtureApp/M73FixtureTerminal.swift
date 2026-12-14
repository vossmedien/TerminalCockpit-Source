import AppKit
import Foundation
import TerminalAPI

@MainActor
final class FixtureTerminalSession: TerminalSession {
    let surface: NSView
    weak var delegate: (any TerminalSessionDelegate)?
    private(set) var isRunning = false
    private(set) var isSurfaceActive = false
    private(set) var processIdentifier: Int32?
    private var snapshot = "Lokaler Accessibility-Teststand\ncodex› "
    private var outputSequence = 0

    init() {
        let view = NSView(frame: .zero)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        surface = view
    }

    func start(configuration: TerminalLaunchConfiguration) {
        isRunning = true
        processIdentifier = 73001
        snapshot = [
            configuration.workingDirectory.path,
            "Lokale Testsession bereit",
            "codex› ",
        ].joined(separator: "\n")
        delegate?.terminalSession(self, didReceive: .started(processIdentifier: 73001))
        delegate?.terminalSession(
            self,
            didReceive: .workingDirectoryChanged(configuration.workingDirectory.path),
        )
    }

    func send(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }
        snapshot.append(text)
        outputSequence += 1
        delegate?.terminalSession(self, didReceive: .outputChanged(sequence: outputSequence))
    }

    func snapshotText() -> String {
        snapshot
    }

    func setSurfaceActive(_ active: Bool) {
        isSurfaceActive = active
    }

    func setFontSize(_: CGFloat) {}

    func resizeSurface(to size: CGSize) {
        surface.setFrameSize(size)
    }

    func focus() {
        surface.window?.makeFirstResponder(surface)
    }

    func interrupt() {
        terminate()
    }

    func terminate() {
        guard isRunning else { return }
        isRunning = false
        processIdentifier = nil
        delegate?.terminalSession(self, didReceive: .terminated(exitCode: 0))
    }

    func forceTerminate() {
        terminate()
    }
}
