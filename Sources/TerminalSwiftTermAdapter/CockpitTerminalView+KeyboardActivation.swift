import AppKit

extension CockpitTerminalView {
    private static var keyboardActivationObservers: [NSObjectProtocol] = []

    /// Passive application/window transition receipts. No event tap, global keyboard capture,
    /// activation retry, polling or first-responder mutation is installed here.
    static func installKeyboardActivationObservation() {
        guard keyboardActivationObservers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            keyboardActivationObservers.append(center.addObserver(
                forName: name, object: NSApplication.shared, queue: .main,
            ) { notification in
                let event = notification.name.rawValue
                MainActor.assumeIsolated { noteActivationTransition(event) }
            })
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            keyboardActivationObservers.append(center.addObserver(
                forName: name, object: nil, queue: .main,
            ) { notification in
                nonisolated(unsafe) let received = notification
                MainActor.assumeIsolated {
                    guard let window = received.object as? NSWindow,
                          window === lastExplicitKeyboardView?.window else { return }
                    noteActivationTransition(received.name.rawValue)
                }
            })
        }
    }
}
