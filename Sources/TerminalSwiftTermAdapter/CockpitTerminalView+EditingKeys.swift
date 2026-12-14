import AppKit
import OSLog
@preconcurrency import SwiftTerm
import TerminalAPI

/// Mac editing shortcuts for the CLI's input box. AppKit turns ⌥⌫, ⌘⌫ and ⌥←/→ into text-view
/// selectors SwiftTerm does not handle, so they sent nothing; without the kitty protocol ⌘← moved
/// by a word. The key monitor asks here first; a key outside the input box stays untouched.
extension CockpitTerminalView {
    static let editKeysLogger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "TerminalEditKeys")
    /// Keys whose press went out as an edit. A CLI that asked for release events would otherwise
    /// see a release for a press it never got.
    static var swallowedKeyUps: Set<UInt16> = []

    /// Exact modifiers only: ⌥⌘←/→ move tiles and VoiceOver keeps its ⌃⌥ keys. Plain ⌫/⌦ never
    /// match, because Claude and Codex delete a mouse selection with them.
    private static let editKeys: [String: TerminalEditCommand] = [
        editKey(51, .command): .deleteToLineStart,
        editKey(51, .option): .deleteWordBackward,
        editKey(51, [.command, .shift]): .clearInput,
        editKey(117, .command): .deleteToLineEnd,
        editKey(117, .option): .deleteWordForward,
        editKey(123, .command): .moveToLineStart,
        editKey(124, .command): .moveToLineEnd,
        editKey(123, .option): .moveWordLeft,
        editKey(124, .option): .moveWordRight,
    ]

    private static func editKey(_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags) -> String {
        "\(keyCode):\(modifiers.rawValue)"
    }

    static func editCommand(for event: NSEvent) -> TerminalEditCommand? {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if let command = editKeys[editKey(event.keyCode, modifiers)] {
            return command
        }
        // By character, so ⌘Z is found on every layout (the German Z sits where the US Y is).
        return modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "z" ? .undo : nil
    }

    /// Called by the key monitor for the focused terminal; true when the key went out as an edit.
    /// ⌘⇧⌫ never falls through: the menu command it would reach clears the active session, which
    /// need not be this tile, and a held key would clear on every repeat.
    func handleEditingKey(_ event: NSEvent) -> Bool {
        guard let command = Self.editCommand(for: event) else { return false }
        if command == .clearInput, event.isARepeat {
            return true
        }
        if !terminalKeyboardModesAgree {
            // SwiftTerm may still encode this key with stale kitty flags. Hold the edit until
            // renderer and headless terminal agree instead of sending CSI into a legacy CLI.
            Self.swallowedKeyUps.insert(event.keyCode)
            return true
        }
        guard applyInputEdit(command) else {
            if command == .clearInput {
                Self.editKeysLogger.notice("clear declined outside the input box")
            }
            return command == .clearInput
        }
        if cliKeyboardFlags.contains(.reportEvents) {
            Self.swallowedKeyUps.insert(event.keyCode)
        }
        return true
    }

    /// The release of a key that went out as an edit stays in the app.
    static func filterKeyUp(_ event: NSEvent) -> NSEvent? {
        swallowedKeyUps.remove(event.keyCode) == nil ? event : nil
    }

    func performInputEdit(_ command: TerminalEditCommand) -> Bool {
        // Public input-edit actions are user menu commands or manual mention cleanup.
        // The automatic clear-check below sends directly and does not advance this counter.
        noteManualInputMutation()
        return applyInputEdit(command)
    }

    /// The keyboard modes the program asked for. Only the headless terminal has seen every byte;
    /// the view's own terminal restarts from a bounded replay whenever the tile comes back.
    ///
    /// A stale replay must never make a legacy CLI receive kitty's CSI key spelling. Those bytes
    /// render as bracketed numbers in its input field and can leave an interrupted session at an
    /// unrelated prompt. Edits wait for both emulators to agree once the renderer is interactive.
    var cliKeyboardFlags: KittyKeyboardFlags {
        terminalKeyboardModesAgree ? terminal.keyboardEnhancementFlags : []
    }

    private var terminalKeyboardModesAgree: Bool {
        isRendererActive && !isRendererReplayInProgress && !isFeedingReplay
            && withStateTerminal(\.keyboardEnhancementFlags) == terminal.keyboardEnhancementFlags
    }

    /// Sends the command's bytes in one write when the caret stands in the CLI's input box and
    /// its profile takes the command; false leaves the key to SwiftTerm.
    private func applyInputEdit(_ command: TerminalEditCommand) -> Bool {
        guard let (context, kitty) = inputEditTarget(for: command) else { return false }
        let dialect = context.profile.dialect
        if command == .clearInput, !context.hasDraft {
            Self.editKeysLogger.notice("clear skipped, no draft")
            return true
        }
        guard let bytes = TerminalEditKeyEncoder.bytes(
            for: command, dialect: dialect, kitty: kitty, inputRows: context.inputRows.count,
        ) else { return false }
        guard !TerminalEditKeyEncoder.containsForbidden(bytes) else {
            Self.editKeysLogger.fault("edit \(command.rawValue, privacy: .public) held back")
            return false
        }
        send(bytes)
        followTypedShadow(command)
        let rows = context.inputRows.count
        Self.editKeysLogger.notice(
            """
            edit \(command.rawValue, privacy: .public) dialect=\(dialect.rawValue, privacy: .public) \
            kitty=\(kitty, privacy: .public) rows=\(rows, privacy: .public)
            """,
        )
        if command == .clearInput {
            scheduleClearCheck(round: 1)
        }
        return true
    }

    /// A hidden tile (another page, minimized) has no live renderer: its screen, caret and keyboard
    /// modes come from the headless emulator, which has parsed every byte. Only programmatic edits
    /// (API `discard_draft`) reach a hidden tile; before, they were always refused there (20.10.2026).
    func inputEditTarget(for command: TerminalEditCommand) -> (TerminalInputEditContext, Bool)? {
        let rendererLive = isRendererActive && !isRendererReplayInProgress
        let flags = rendererLive ? cliKeyboardFlags : withStateTerminal(\.keyboardEnhancementFlags)
        guard let inputEditGate, !hasMarkedText(), !rendererLive || terminalKeyboardModesAgree,
              flags.isSubset(of: [.disambiguate, .reportEvents, .reportAlternates])
        else { return nil }
        let cursor = rendererLive
            ? (terminal.buffer.y, terminal.buffer.x) : withStateTerminal { ($0.buffer.y, $0.buffer.x) }
        let caret = TerminalCaretSnapshot(screen: liveScreenText(), row: cursor.0, column: cursor.1)
        guard let context = inputEditGate(caret), context.inputRows.contains(caret.row),
              context.profile.commands.contains(command)
        else { return nil }
        return (context, !flags.isEmpty)
    }

    /// The typed-text shadow follows deletes it can follow. After an edit it cannot follow (undo, a
    /// delete after the caret) it is dropped: an "@o" the CLI no longer shows must not take the
    /// next Return; the text then simply reaches the CLI. Moves leave the text as it is.
    private func followTypedShadow(_ command: TerminalEditCommand) {
        switch command {
        case .deleteToLineStart, .clearInput, .undo, .deleteToLineEnd, .deleteWordForward:
            typedSinceSubmit = ""
            userInputProvenance = .init()
        case .deleteWordBackward:
            typedSinceSubmit = Self.droppingLastWord(typedSinceSubmit)
        default:
            invalidatePastedDraftOwnership()
        }
    }

    static func droppingLastWord(_ text: String) -> String {
        let withoutSpace = text.reversed().drop { $0.isWhitespace }
        return String(withoutSpace.drop { !$0.isWhitespace }.reversed())
    }

    /// A CLI still drawing, or a draft taller than its box shows, can keep text after one clear.
    /// Up to two more rounds follow; a key pressed in the tile meanwhile cancels them.
    private func scheduleClearCheck(round: Int) {
        inputClearCheck?.cancel()
        inputClearCheck = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled else { return }
            inputClearCheck = nil
            guard let (context, kitty) = inputEditTarget(for: .clearInput), context.hasDraft else {
                Self.editKeysLogger.notice("clear done after \(round, privacy: .public) round(s)")
                return
            }
            guard round <= 2 else {
                Self.editKeysLogger.notice("clear left text after \(round, privacy: .public) rounds")
                return
            }
            send(TerminalEditKeyEncoder.clear(
                rows: context.inputRows.count, dialect: context.profile.dialect, kitty: kitty,
            ))
            scheduleClearCheck(round: round + 1)
        }
    }
}
