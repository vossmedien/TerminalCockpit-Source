import AppKit
import SwiftUI
import TerminalAPI

struct TerminalSurfaceView: NSViewRepresentable {
    let session: any TerminalSession

    func makeNSView(context _: Context) -> NSView {
        session.surface
    }

    func updateNSView(_: NSView, context _: Context) {}
}
