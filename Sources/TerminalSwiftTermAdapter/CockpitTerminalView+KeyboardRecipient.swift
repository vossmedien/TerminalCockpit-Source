import AppKit
import OSLog

extension CockpitTerminalView {
    private struct KeyboardRecipient: Equatable {
        let appActive: Bool
        let keyWindow: Bool
        let responderType: String
        let terminal: Bool
        let terminalID: UUID?
        let eventWindowNumber: Int?
        let keyWindowNumber: Int?
        let modal: Bool
        let sheet: Bool
        let frontmostProcess: Int32?
    }

    static let focusLogger = Logger(
        subsystem: "de.exampleorg.TerminalCockpit", category: "TerminalKeyboardRecipient",
    )
    private static var previousKeyboardRecipient: KeyboardRecipient?
    private static var receivedKeyboardEvents: UInt64 = 0
    weak static var lastExplicitKeyboardView: CockpitTerminalView?

    /// Observe real keyboard delivery before any repair or synthetic focus action. Log only
    /// changes of recipient identity and activation state, never keys, modifiers, drafts or output.
    static func noteKeyboardRecipient(_ event: NSEvent) {
        if receivedKeyboardEvents < UInt64.max {
            receivedKeyboardEvents += 1
        }
        let responder = event.window?.firstResponder
        let recipient = KeyboardRecipient(
            appActive: NSApplication.shared.isActive,
            keyWindow: event.window?.isKeyWindow == true,
            responderType: responder.map { NSStringFromClass(type(of: $0)) } ?? "none",
            terminal: responder is CockpitTerminalView,
            terminalID: (responder as? CockpitTerminalView)?.keyboardRecipientID,
            eventWindowNumber: event.window?.windowNumber,
            keyWindowNumber: NSApplication.shared.keyWindow?.windowNumber,
            modal: NSApplication.shared.modalWindow != nil,
            sheet: event.window?.attachedSheet != nil,
            frontmostProcess: NSWorkspace.shared.frontmostApplication?.processIdentifier,
        )
        guard recipient != previousKeyboardRecipient else { return }
        previousKeyboardRecipient = recipient
        focusLogger.notice("""
        keyboard recipient active=\(recipient.appActive, privacy: .public) keyWindow=\(
            recipient.keyWindow,
            privacy: .public,
        ) \
        terminal=\(recipient.terminal, privacy: .public) type=\(recipient.responderType, privacy: .public) \
        view=\(recipient.terminalID?.uuidString ?? "none", privacy: .public) \
        window=\(recipient.eventWindowNumber ?? -1, privacy: .public) \
        key=\(recipient.keyWindowNumber ?? -1, privacy: .public) \
        modal=\(recipient.modal, privacy: .public) sheet=\(recipient.sheet, privacy: .public) \
        front=\(recipient.frontmostProcess ?? -1, privacy: .public) \
        received=\(receivedKeyboardEvents, privacy: .public)
        """)
    }

    /// Gesture receipts, never key content. Re-arm the next key receipt so an unchanged recipient
    /// cannot hide physical delivery after another click or activation transition.
    func noteMouseFocus(completed: Bool, phase: String = "beforeMouseDown") {
        Self.lastExplicitKeyboardView = self
        Self.previousKeyboardRecipient = nil
        let applicationActive = NSApplication.shared.isActive
        let keyWindow = window?.isKeyWindow == true
        let exactResponder = window?.firstResponder === self
        let responder = window?.firstResponder.map { NSStringFromClass(type(of: $0)) } ?? "none"
        let identity = keyboardRecipientID.uuidString
        let modal = NSApplication.shared.modalWindow != nil
        let hasSheet = window?.attachedSheet != nil
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        Self.focusLogger.notice("""
        terminal click focus completed=\(completed, privacy: .public) \
        phase=\(phase, privacy: .public) \
        active=\(applicationActive, privacy: .public) keyWindow=\(keyWindow, privacy: .public) \
        exactResponder=\(exactResponder, privacy: .public) type=\(responder, privacy: .public) \
        view=\(identity, privacy: .public) modal=\(modal, privacy: .public) sheet=\(hasSheet, privacy: .public) \
        front=\(frontmost, privacy: .public) received=\(Self.receivedKeyboardEvents, privacy: .public)
        """)
    }

    static func noteActivationTransition(_ name: String) {
        previousKeyboardRecipient = nil
        guard let view = lastExplicitKeyboardView, let window = view.window, window.isVisible else { return }
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        let responder = window.firstResponder.map { NSStringFromClass(type(of: $0)) } ?? "none"
        focusLogger.notice("""
        terminal activation event=\(name, privacy: .public) \
        active=\(NSApplication.shared.isActive, privacy: .public) \
        keyWindow=\(window.isKeyWindow, privacy: .public) \
        exactResponder=\(window.firstResponder === view, privacy: .public) \
        type=\(responder, privacy: .public) view=\(view.keyboardRecipientID.uuidString, privacy: .public) \
        front=\(frontmost, privacy: .public) received=\(receivedKeyboardEvents, privacy: .public)
        """)
    }
}
