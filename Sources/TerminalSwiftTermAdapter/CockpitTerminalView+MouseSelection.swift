import AppKit
import TerminalAPI

/// A mouse selection in the CLI's input box acts like one in a Mac text field. Claude deletes its
/// own selection only on a plain Backspace: its ⌘⌫ and ⌥⌫ act at the caret, and typed or pasted
/// text lands at the caret beside the selection. Here those keys delete the selection first, in
/// the same write as the text (replayed on Claude Code 2.1.284, 29.09.2026).
extension CockpitTerminalView {
    private static let selectionDeletes: Set<TerminalEditCommand> = [
        .deleteToLineStart, .deleteWordBackward, .deleteToLineEnd, .deleteWordForward,
    ]

    /// Called by the key monitor before the editing keys; true when the key replaced or deleted
    /// the selection.
    func handleSelectionKey(_ event: NSEvent) -> Bool {
        guard mouseSelection.armed != nil else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let cut = modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "x"
        let deletes = cut || Self.editCommand(for: event).map(Self.selectionDeletes.contains) == true
        let typed = modifiers.isDisjoint(with: [.command, .control]) ? Self.printable(event) : nil
        guard deletes || typed != nil, selectionIsInInputBox() else { return false }
        send([0x7F] + Array((typed ?? "").utf8))
        // The shadow cannot know what the selection held.
        typedSinceSubmit = ""
        if cliKeyboardFlags.contains(.reportEvents) {
            Self.swallowedKeyUps.insert(event.keyCode)
        }
        let kind = typed == nil ? (cut ? "cut" : "delete") : "replace"
        Self.editKeysLogger.notice("mouse selection \(kind, privacy: .public)")
        return true
    }

    /// A paste over the selection replaces it, as typing does; the paste follows the delete.
    func deleteMouseSelectionBeforePaste() {
        guard mouseSelection.armed != nil, selectionIsInInputBox() else { return }
        send([0x7F])
        typedSinceSubmit = ""
        Self.editKeysLogger.notice("mouse selection replace by paste")
    }

    /// The copy came from a drag or a multi-click inside the input box, the caret stands there,
    /// the CLI's profile takes the delete, and the draft on screen still holds the copied text.
    private func selectionIsInInputBox() -> Bool {
        guard let armed = mouseSelection.armed,
              let (context, _) = inputEditTarget(for: .deleteMouseSelection),
              context.inputRows.contains(armed.rows.lowerBound), context.inputRows.contains(armed.rows.upperBound)
        else { return false }
        let lines = liveScreenText().components(separatedBy: "\n")
        let rows = context.inputRows.clamped(to: 0 ..< lines.count)
        let draft = Self.comparable(lines[rows].joined())
        let copied = Self.comparable(armed.text)
        return !copied.isEmpty && draft.contains(copied)
    }

    /// Text without the prompt mark and without spacing, which wrapping and indentation change.
    nonisolated static func comparable(_ text: String) -> String {
        String(text.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !["❯", "›"].contains(Character($0))
        }.map(Character.init))
    }

    /// The text a plain or Option key types; nil for control and function keys and dead keys.
    nonisolated static func printable(_ event: NSEvent) -> String? {
        guard let characters = event.characters, !characters.isEmpty,
              !characters.unicodeScalars.contains(where: isControl)
        else { return nil }
        return characters
    }

    private nonisolated static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || scalar.value == 0x7F || (0xF700 ... 0xF8FF).contains(scalar.value)
    }
}
