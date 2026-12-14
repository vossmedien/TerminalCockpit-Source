import AppKit
import SwiftUI

struct InteractiveTerminalSurface: NSViewRepresentable {
    let runtime: WorkspaceSessionRuntime
    let ownerID: UUID
    var focusesOnAppear = false
    var keyboardFocusRequest: TerminalFocusRequest?

    func makeCoordinator() -> Coordinator {
        Coordinator(runtime: runtime, ownerID: ownerID, focusesOnAppear: focusesOnAppear)
    }

    func makeNSView(context: Context) -> NSView {
        let view = runtime.lifecycle.surface
        context.coordinator.observeSheets(view)
        context.coordinator.focusWhenReady(view, request: keyboardFocusRequest)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        runtime.lifecycle.resize(to: view.bounds.size)
        context.coordinator.focusWhenReady(view, request: keyboardFocusRequest)
    }

    /// The terminal fills whatever it is offered; its rows and columns follow from that size, never the
    /// reverse. Every layout minimum reported here reaches the window root, and the `.inspector` split view
    /// hosts that root as a platform view: a minimum above the window height makes the whole interface
    /// overflow centered, hiding the session header at the top and the input line at the bottom.
    /// AppKit can report such a minimum by itself: an autoresizing subview smaller than the surface, like
    /// a Metal view that lags a resize, turns the difference into a required height.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView _: NSView, context _: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    static func dismantleNSView(_: NSView, coordinator: Coordinator) {
        coordinator.cancelFocus()
        coordinator.stopObservingSheets()
        coordinator.runtime.detach(ownerID: coordinator.ownerID)
    }

    @MainActor
    final class Coordinator {
        let runtime: WorkspaceSessionRuntime
        let ownerID: UUID
        private let focusesOnAppear: Bool
        private var focusTask: Task<Void, Never>?
        private var requestedFocus: TerminalFocusRequest?
        private var observedRequestID: UUID?
        private var attemptID = UUID()
        private var attemptedInitialFocus = false
        private var sheetFocus: TerminalSheetFocusRestoration?

        init(runtime: WorkspaceSessionRuntime, ownerID: UUID, focusesOnAppear: Bool) {
            self.runtime = runtime
            self.ownerID = ownerID
            self.focusesOnAppear = focusesOnAppear
        }

        func focusWhenReady(_ view: NSView, request: TerminalFocusRequest?) {
            if observedRequestID != request?.id {
                cancelFocus()
                observedRequestID = request?.id
                requestedFocus = request
            }
            if requestedFocus == nil, focusesOnAppear, !attemptedInitialFocus,
               let initial = TerminalKeyboardFocusIntents.shared.initialRequest(runtime: runtime, view: view) {
                attemptedInitialFocus = true
                requestedFocus = initial
            }
            guard focusTask == nil, let requestedFocus,
                  TerminalKeyboardFocusIntents.shared.isCurrent(requestedFocus) else { return }
            let generation = UUID()
            attemptID = generation
            focusTask = Task { @MainActor [weak self, weak view] in
                guard let self else { return }
                defer {
                    TerminalKeyboardFocusIntents.shared.cancel(requestedFocus)
                    if attemptID == generation {
                        focusTask = nil
                        self.requestedFocus = nil
                    }
                }
                await performFocusAttempt(requestedFocus, generation: generation, view: view)
            }
        }

        func observeSheets(_ view: NSView) {
            sheetFocus = TerminalSheetFocusRestoration(runtime: runtime, ownerID: ownerID, view: view)
        }

        func stopObservingSheets() {
            sheetFocus?.cancel()
            sheetFocus = nil
        }

        private func performFocusAttempt(_ request: TerminalFocusRequest, generation: UUID, view: NSView?) async {
            // Abfrageschleife: nur während Start/Fokus der Kachel (50 ms bis wenige s); der Vorgang begrenzt die Laufzeit, in Ruhe keine Kosten.
            while !Task.isCancelled {
                guard !Task.isCancelled, attemptID == generation,
                      TerminalKeyboardFocusIntents.shared.isCurrent(request), let view else { return }
                // A surface can be created before its owner lease/window has arrived. The
                // original bounded intent survives readiness; another user action still cancels it.
                if runtime.attachedOwnerID == ownerID, applyFocus(request, view: view) {
                    return
                }
                do { try await Task.sleep(for: .milliseconds(50)) }
                catch { return }
            }
        }

        private func applyFocus(_ request: TerminalFocusRequest, view: NSView) -> Bool {
            guard TerminalKeyboardFocusIntents.shared.mayFocus(
                request, runtime: runtime, ownerID: ownerID, view: view,
            ), let window = view.window else { return false }
            if request.activatesApplication {
                runtime.lifecycle.focus()
            } else if NSApplication.shared.isActive, window.isKeyWindow {
                window.makeFirstResponder(view)
            }
            return TerminalKeyboardFocusIntents.shared.isCurrent(request)
                && NSApplication.shared.isActive && window.isKeyWindow && window.firstResponder === view
        }

        func cancelFocus() {
            attemptID = UUID()
            focusTask?.cancel()
            focusTask = nil
            if let requestedFocus {
                TerminalKeyboardFocusIntents.shared.cancel(requestedFocus)
            }
            requestedFocus = nil
        }
    }
}
