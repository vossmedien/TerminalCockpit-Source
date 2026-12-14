import AppKit

extension CockpitTerminalView {
    private static var submitMonitor: Any?

    /// SwiftTerm handles keys itself and does not let subclasses override `keyDown`, so a local
    /// event monitor asks the focused terminal's interceptor before Return reaches the process.
    static func installSubmitMonitor() {
        guard submitMonitor == nil else { return }
        installKeyboardActivationObservation()
        submitMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .scrollWheel]) { event in
            // Local monitors run on the main thread; the event itself never leaves it.
            nonisolated(unsafe) let received = event
            let consumed = MainActor.assumeIsolated {
                if received.type == .scrollWheel {
                    noteScrollWheel(received)
                    return false // Observe the gesture; SwiftTerm receives the original event.
                }
                if received.type == .keyUp {
                    noteDiagnosticKey(received)
                }
                return received.type == .keyUp ? filterKeyUp(received) == nil : filterSubmit(received) == nil
            }
            return consumed ? nil : event
        }
    }

    /// Returns nil when a plain Return in a focused terminal was taken by its interceptor, or a
    /// Mac editing key went to the input box as its edit.
    static func filterSubmit(_ event: NSEvent) -> NSEvent? {
        let returnKeys: Set<UInt16> = [36, 76]
        guard event.type == .keyDown else { return event }
        noteKeyboardRecipient(event)
        noteDiagnosticKey(event)
        let focused = noteKeyDown(event)
        focused?.noteInputLatencyKey(event)
        focused?.metalFramePacer?.noteTypingInteraction()
        if let focused, isSubmissionKey(event),
           focused.workInputRestriction?() != nil || focused.submitRestriction?(focused.typedSinceSubmit) != nil {
            // Keep the draft and its ownership intact. A later explicit Return can submit it
            // when the hold clears; neither an interceptor nor a native selection runs now.
            swallowedKeyUps.insert(event.keyCode)
            NSSound.beep()
            return nil
        }
        if focused?.handleSelectionKey(event) == true || focused?.handleEditingKey(event) == true {
            return nil
        }
        guard returnKeys.contains(event.keyCode) else {
            focused?.recordTyped(event)
            return event
        }
        // macOS maps Control-Return to "show contextual menu"; in a terminal it is a key for the CLI
        // (e.g. to send a message while a turn runs). A CLI with the kitty keyboard protocol gets the
        // real Control-Return; otherwise it is a plain Return, as in Terminal.app.
        if event.modifierFlags.intersection([.shift, .option, .command, .control]) == .control,
           let view = event.window?.firstResponder as? CockpitTerminalView {
            // Like Return, a typed "@o …" still goes to the coordinator first.
            let typed = view.typedSinceSubmit
            view.typedSinceSubmit = ""
            defer { view.userInputProvenance = .init() }
            if let interceptor = view.submitInterceptor, interceptor(typed) {
                view.lastUserKeyAt = nil
                return nil
            }
            if view.terminal.keyboardEnhancementFlags.isEmpty {
                view.send(txt: "\r")
            } else {
                view.keyDown(with: event)
            }
            return nil
        }
        guard event.modifierFlags.isDisjoint(with: [.shift, .option, .command, .control]),
              let view = event.window?.firstResponder as? CockpitTerminalView
        else { return event }
        return view.offerReturn() ? nil : event
    }

    private static func isSubmissionKey(_ event: NSEvent) -> Bool {
        // All Return modifiers and keypad Return can submit in a CLI. Ctrl+J/Ctrl+M are
        // equivalent LF/CR input in legacy terminals and must not bypass the same hold.
        [36, 76].contains(event.keyCode)
            || event.characters?.unicodeScalars.contains(where: { $0.value == 10 || $0.value == 13 }) == true
    }

    private static func noteDiagnosticKey(_ event: NSEvent) {
        guard let view = diagnosticKeyboardView, let probe = view.diagnosticKeyboardProbe,
              probe.isCapturing, event.window === view.window else { return }
        guard view.diagnosticFocusOwner == .fixture else {
            // Outside the fixture, retain only changed focus ownership; no key category or code.
            if probe.records.last?.focusOwner != view.diagnosticFocusOwner {
                view.noteDiagnosticKeyboardState(source: .checkpoint)
            }
            return
        }
        guard let category = diagnosticInputClass(event) else { return }
        view.noteDiagnosticKeyboardState(source: event.type == .keyUp ? .keyUp : .keyDown, inputClass: category)
    }

    private static func diagnosticInputClass(_ event: NSEvent) -> TerminalKeyboardInputClass? {
        if isSubmissionKey(event) {
            return .submit
        }
        if [51, 117].contains(event.keyCode) {
            return .delete
        }
        if [48, 53, 115, 116, 119, 121, 123, 124, 125, 126].contains(event.keyCode) {
            return .navigation
        }
        if event.modifierFlags.contains(.control), ["u", "w"].contains(event.charactersIgnoringModifiers ?? "") {
            return .delete
        }
        return printable(event) == nil ? nil : .character
    }

    /// A plain Return goes to the interceptor with what was typed; true when it took it. The Cockpit
    /// then clears the input: no user typing is under way, and what it enters must not wait for it.
    private func offerReturn() -> Bool {
        guard let interceptor = submitInterceptor else { return false }
        let typed = typedSinceSubmit
        typedSinceSubmit = ""
        defer { userInputProvenance = .init() }
        guard interceptor(typed) else { return false }
        lastUserKeyAt = nil
        return true
    }

    /// Every key down in a terminal: automatic input waits, a pending clear check stops, and the
    /// release held back for an earlier press of this key is no longer owed.
    private static func noteKeyDown(_ event: NSEvent) -> CockpitTerminalView? {
        swallowedKeyUps.remove(event.keyCode)
        let view = event.window?.firstResponder as? CockpitTerminalView
        view?.noteManualInputMutation()
        view?.lastUserKeyAt = Date()
        view?.inputClearCheck?.cancel()
        return view
    }

    /// Follows plain typing; Backspace removes a character, Ctrl+W a word, Ctrl+U the line. A
    /// modified Backspace that reaches here was no edit and sent nothing.
    func recordTyped(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control])
        // Recalling an earlier draft or undoing an edit invalidates ownership of its contents.
        if [123, 124, 125, 126].contains(event.keyCode)
            || (flags == .command && event.charactersIgnoringModifiers?.lowercased() == "z") {
            typedSinceSubmit = ""
            userInputProvenance = .init()
        }
        if event.keyCode == 51 {
            if event.modifierFlags.isDisjoint(with: [.command, .control, .option]) {
                _ = typedSinceSubmit.popLast()
            }
        } else if flags == .control, event.charactersIgnoringModifiers == "u" {
            typedSinceSubmit = ""
        } else if flags == .control, event.charactersIgnoringModifiers == "w" {
            typedSinceSubmit = Self.droppingLastWord(typedSinceSubmit)
        } else if flags.isEmpty, let characters = event.characters,
                  !characters.unicodeScalars
                  .contains(where: { $0.value < 0x20 || (0xF700 ... 0xF8FF).contains($0.value) }) {
            typedSinceSubmit += characters
        }
    }
}
