import AppKit
import CockpitInboxFeature
import CoreDomain
import CoreGraphics

struct TerminalFocusRequest: Equatable {
    let id = UUID()
    let activatesApplication: Bool
}

/// One bounded UI focus intent, never a keyboard router. No key contents are read or retained.
@MainActor
final class TerminalKeyboardFocusIntents {
    static let shared = TerminalKeyboardFocusIntents()

    @MainActor
    private final class Pending {
        let request: TerminalFocusRequest
        let sessionID: SessionID
        let accountID: AccountID
        let threadID: String?
        let inputEpoch: [UInt32]
        let deadline: Double
        var runtimeID: ObjectIdentifier?
        var processID: Int32?
        var ownerID: UUID?
        var viewID: ObjectIdentifier?
        weak var window: NSWindow?
        weak var responder: NSResponder?

        init(
            request: TerminalFocusRequest, sessionID: SessionID, accountID: AccountID,
            threadID: String?, runtime: WorkspaceSessionRuntime?, window: NSWindow?,
        ) {
            self.request = request
            self.sessionID = sessionID
            self.accountID = accountID
            self.threadID = threadID
            runtimeID = runtime.map(ObjectIdentifier.init)
            processID = runtime?.lifecycle.processIdentifier
            self.window = window
            responder = window?.firstResponder
            inputEpoch = TerminalKeyboardFocusIntents.inputEpoch()
            deadline = ProcessInfo.processInfo.systemUptime + (request.activatesApplication ? 10 : 0.5)
        }
    }

    private var pending: Pending?
    private var inputMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var sheetObserver: NSObjectProtocol?

    func request(session: WorkspaceSession, runtime: WorkspaceSessionRuntime?) -> TerminalFocusRequest {
        installCancellation()
        let request = TerminalFocusRequest(activatesApplication: true)
        pending = Pending(
            request: request, sessionID: session.id, accountID: session.accountID, threadID: session.threadID,
            runtime: runtime, window: NSApplication.shared.currentEvent?.window ?? NSApplication.shared.keyWindow
                ?? NSApplication.shared.mainWindow,
        )
        return request
    }

    /// A newly presented focused pane may take focus only in the already active key window.
    /// Descriptor/output updates cannot create another request or activate the application.
    func initialRequest(runtime: WorkspaceSessionRuntime, view: NSView) -> TerminalFocusRequest? {
        guard pending == nil, NSApplication.shared.isActive,
              let window = view.window ?? NSApplication.shared.keyWindow, window.isKeyWindow,
              window.attachedSheet == nil else { return nil }
        installCancellation()
        let request = TerminalFocusRequest(activatesApplication: false)
        pending = Pending(
            request: request, sessionID: runtime.sessionID, accountID: runtime.accountID,
            threadID: runtime.threadID, runtime: runtime, window: window,
        )
        return request
    }

    func cancel(_ request: TerminalFocusRequest) {
        if pending?.request == request {
            pending = nil
        }
    }

    func isCurrent(_ request: TerminalFocusRequest) -> Bool {
        guard let pending, pending.request == request else { return false }
        guard ProcessInfo.processInfo.systemUptime <= pending.deadline,
              Self.inputEpoch() == pending.inputEpoch else {
            cancel(request)
            return false
        }
        return true
    }

    func mayFocus(
        _ request: TerminalFocusRequest, runtime: WorkspaceSessionRuntime, ownerID: UUID, view: NSView,
    ) -> Bool {
        guard isCurrent(request), let pending else { return false }
        guard runtime.sessionID == pending.sessionID, runtime.accountID == pending.accountID,
              runtime.threadID == pending.threadID, runtime.attachedOwnerID == ownerID,
              pending.runtimeID == nil || pending.runtimeID == ObjectIdentifier(runtime),
              pending.processID == nil || pending.processID == runtime.lifecycle.processIdentifier,
              pending.ownerID == nil || pending.ownerID == ownerID,
              pending.viewID == nil || pending.viewID == ObjectIdentifier(view),
              view === runtime.lifecycle.surface else {
            cancel(request)
            return false
        }
        pending.runtimeID = ObjectIdentifier(runtime)
        pending.processID = runtime.lifecycle.processIdentifier
        pending.ownerID = ownerID
        pending.viewID = ObjectIdentifier(view)
        guard runtime.lifecycle.isRunning, let window = view.window,
              !view.isHiddenOrHasHiddenAncestor, view.bounds.width > 0, view.bounds.height > 0 else { return false }
        if pending.window == nil {
            pending.window = window
            pending.responder = window.firstResponder
        }
        guard pending.window === window else { return false }
        guard window.isVisible, window.attachedSheet == nil,
              !NSApplication.shared.isActive || NSApplication.shared.keyWindow == nil
              || NSApplication.shared.keyWindow === window,
              window.firstResponder === pending.responder || window.firstResponder === view else {
            cancel(request)
            return false
        }
        return true
    }

    private func installCancellation() {
        guard inputMonitor == nil else { return }
        inputMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel],
        ) { [weak self] event in
            MainActor.assumeIsolated { self?.pending = nil }
            return event
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: NSApplication.shared, queue: .main,
        ) { [weak self] _ in MainActor.assumeIsolated { self?.pending = nil } }
        sheetObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willBeginSheetNotification, object: nil, queue: .main,
        ) { [weak self] _ in MainActor.assumeIsolated { self?.pending = nil } }
    }

    /// Aggregate counters also fence physical input outside this app before delayed activation.
    /// No event tap, global keyboard monitor, permissions, event contents or logging are involved.
    static func inputEpoch() -> [UInt32] {
        [CGEventType.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel].map {
            CGEventSource.counterForEventType(.combinedSessionState, eventType: $0)
        }
    }
}
