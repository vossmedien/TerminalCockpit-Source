import AppKit
import CoreDomain

/// Return focus only to the exact live surface that yielded it to a sheet in this window.
/// No keyboard routing, application activation, process control or background focus repair.
@MainActor
final class TerminalSheetFocusRestoration {
    private struct Binding {
        let id = UUID()
        let accountID: AccountID
        let threadID: String?
        let processID: Int32?
    }

    private let runtime: WorkspaceSessionRuntime
    private let ownerID: UUID
    private weak var view: NSView?
    private weak var sheet: NSWindow?
    private var binding: Binding?
    private var observers: [NSObjectProtocol] = []
    private var restoreTask: Task<Void, Never>?

    init(runtime: WorkspaceSessionRuntime, ownerID: UUID, view: NSView) {
        self.runtime = runtime
        self.ownerID = ownerID
        self.view = view
        for name in [NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main,
            ) { [weak self] notification in
                guard let window = notification.object as? NSWindow else { return }
                let windowID = ObjectIdentifier(window)
                let begins = notification.name == NSWindow.willBeginSheetNotification
                MainActor.assumeIsolated { self?.receive(windowID: windowID, begins: begins) }
            })
        }
    }

    private func receive(windowID: ObjectIdentifier, begins: Bool) {
        guard let view, let window = view.window, ObjectIdentifier(window) == windowID else { return }
        if begins {
            restoreTask?.cancel()
            binding = nil
            guard NSApplication.shared.isActive, window.isKeyWindow, window.firstResponder === view,
                  runtime.attachedOwnerID == ownerID, runtime.lifecycle.isRunning else { return }
            binding = Binding(
                accountID: runtime.accountID, threadID: runtime.threadID,
                processID: runtime.lifecycle.processIdentifier,
            )
            sheet = window.attachedSheet
            let bindingID = binding?.id
            restoreTask = Task { @MainActor [weak self, weak window] in
                await Task.yield()
                guard !Task.isCancelled, self?.binding?.id == bindingID else { return }
                self?.sheet = window?.attachedSheet
            }
        } else if let binding {
            restoreTask?.cancel()
            self.binding = nil
            let inputEpoch = TerminalKeyboardFocusIntents.inputEpoch()
            restoreTask = Task { @MainActor [weak self, weak view, weak window] in
                // SwiftUI finishes its presentation/responder bookkeeping after the notification.
                await Task.yield()
                guard !Task.isCancelled, let self, let view, let window,
                      TerminalKeyboardFocusIntents.inputEpoch() == inputEpoch,
                      mayRestore(binding, view: view, window: window) else { return }
                if !window.isKeyWindow {
                    window.makeKey()
                }
                window.makeFirstResponder(view)
            }
        }
    }

    private func mayRestore(_ binding: Binding, view: NSView, window: NSWindow) -> Bool {
        let application = NSApplication.shared
        guard application.isActive, application.modalWindow == nil,
              window.isVisible, window.attachedSheet == nil, view.window === window,
              !view.isHiddenOrHasHiddenAncestor, view.bounds.width > 0, view.bounds.height > 0,
              view === runtime.lifecycle.surface, runtime.attachedOwnerID == ownerID,
              runtime.lifecycle.isRunning, runtime.accountID == binding.accountID,
              runtime.threadID == binding.threadID, runtime.lifecycle.processIdentifier == binding.processID,
              application.keyWindow == nil || application.keyWindow === window || application.keyWindow === sheet
        else { return false }
        // Preserve a text field, another terminal, or any other newly selected control.
        let responder = window.firstResponder
        return responder == nil || responder === view || responder === window || responder === sheet
    }

    func cancel() {
        restoreTask?.cancel()
        restoreTask = nil
        binding = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }
}
