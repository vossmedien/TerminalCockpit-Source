import AppKit
import Foundation
import SwiftTerm

extension CockpitTerminalView {
    /// Mouse and focus reports may leave this tile only while no other tile holds the keyboard and
    /// pointer. From a background tile the same bytes reach a session that never asked for them: the
    /// leading Escape aborts its running turn and the rest lands in its input line (29.10.2026).
    var acceptsTerminalReports: Bool {
        // Without a window there is no other tile to protect (headless, tests, before display).
        guard let window else { return true }
        guard let responder = window.firstResponder else { return true }
        return !Self.isHandledByAnotherTile(responder, than: self)
    }

    /// True only when the responder is inside another terminal view: then the user works there.
    static func isHandledByAnotherTile(_ responder: NSResponder, than view: CockpitTerminalView) -> Bool {
        guard let responderView = responder as? NSView else { return false }
        var node: NSView? = responderView
        while let current = node {
            if let terminal = current as? CockpitTerminalView {
                return terminal !== view
            }
            node = current.superview
        }
        return false
    }
}
