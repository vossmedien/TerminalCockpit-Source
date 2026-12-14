import AppKit
import Darwin
import Foundation
import TerminalAPI

extension SwiftTermSession: TerminalProcessIdentityReading {
    /// Validate the retained birth identity; an unbound or replaced process stays unavailable.
    public var existingProcessIdentity: TerminalProcessIdentity? {
        guard let identity = resourceProcessIdentity, isRunning,
              processIdentifier == identity.processIdentifier,
              Self.captureProcessIdentity(identity.processIdentifier) == identity else { return nil }
        return identity
    }

    /// Called synchronously only after local start or host start/reattach succeeds.
    func bindStartedProcessIdentity() {
        guard isRunning, let processIdentifier else { return }
        resourceProcessIdentity = Self.captureProcessIdentity(processIdentifier)
    }

    static func captureProcessIdentity(_ pid: Int32) -> TerminalProcessIdentity? {
        TerminalProcessIdentity.capture(pid)
    }
}

public extension SwiftTermSession {
    func currentViewportText() -> String {
        terminalView.viewportText()
    }

    func liveScreenText() -> String {
        terminalView.liveScreenText()
    }

    func lastUserKeystroke() -> Date? {
        terminalView.lastUserKeyAt
    }

    func snapshotText() -> String {
        terminalView.withStateTerminal { String(data: $0.getBufferAsData(kind: .active), encoding: .utf8) ?? "" }
    }

    func setSurfaceActive(_ active: Bool) {
        terminalView.setRendererActive(active)
    }

    func setFontSize(_ size: CGFloat) {
        guard size.isFinite, size > 0, terminalView.font.pointSize != size else { return }
        terminalView.flushHeadlessBeforeResize()
        terminalView.font = .monospacedSystemFont(ofSize: size, weight: .regular)
        terminalView.forwardHostStreamSize()
    }
}
