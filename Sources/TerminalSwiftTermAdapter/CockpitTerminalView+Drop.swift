import AppKit
import OSLog

extension CockpitTerminalView {
    static let dropLogger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "TerminalDrop")

    /// The first click in an inactive terminal also selects its keyboard recipient.
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    /// Used only by a click or an explicit user focus action, never by background output.
    @discardableResult
    func focusForUserInteraction() -> Bool {
        guard let window, window.attachedSheet == nil else { return false }
        if window.isVisible {
            let application = NSApplication.shared
            application.activate()
            // Cooperative activation is a request, not proof that physical keys will reach
            // this app. An explicit user click/focus action may bring it forward; background
            // output never calls this path. Retain that guarantee while AppKit supports it.
            if !application.isActive {
                application.activate(ignoringOtherApps: true)
            }
            window.makeKeyAndOrderFront(nil)
        }
        return window.makeFirstResponder(self)
            && NSApplication.shared.isActive && window.isKeyWindow && window.firstResponder === self
    }

    /// SwiftTerm forwards clicks to TUIs with mouse reporting without taking keyboard focus, so a
    /// click into the terminal would leave typing and Return with whatever view had focus before.
    override func mouseDown(with event: NSEvent) {
        // A restricted account still needs focus for copy and the allowed interrupt keys,
        // including when a notice or another control previously took the first responder.
        let focused = focusForUserInteraction()
        noteMouseFocus(completed: focused)
        defer { noteMouseFocus(completed: focused, phase: "afterMouseDown") }
        guard workInputRestriction?() == nil else { return }
        invalidatePastedDraftOwnership()
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        noteMouseFocus(completed: window?.firstResponder === self, phase: "afterMouseUp")
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let types = sender.draggingPasteboard.types?.map(\.rawValue).joined(separator: ",") ?? "-"
        let hasHandler = fileDropHandler != nil
        Self.dropLogger.notice("drop entered handler=\(hasHandler, privacy: .public) types=\(types, privacy: .public)")
        return fileDropHandler != nil && Self.hasDroppableContent(sender.draggingPasteboard) ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        noteManualInputMutation()
        guard let fileDropHandler else { return false }
        Self.dropLogger.notice("drop perform")
        let items = Self.droppedItems(from: sender.draggingPasteboard)
        Self.dropLogger
            .notice(
                "drop items urls=\(items.urls.count, privacy: .public) images=\(items.images.count, privacy: .public)",
            )
        let accepted = fileDropHandler(items.urls, items.images)
        Self.dropLogger.notice("drop handled=\(accepted, privacy: .public)")
        return accepted
    }

    static func droppedItems(from pasteboard: NSPasteboard) -> (urls: [URL], images: [Data]) {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ?? [])
            .compactMap { ($0 as? NSURL) as URL? }
        if urls.isEmpty {
            for type in [NSPasteboard.PasteboardType.png, .tiff] {
                if let data = pasteboard.data(forType: type) {
                    return (urls, [data])
                }
            }
        }
        return (urls, [])
    }

    static func hasDroppableContent(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            || pasteboard.availableType(from: [.png, .tiff]) != nil
    }
}
