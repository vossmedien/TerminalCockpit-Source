import TerminalAPI

/// The bytes a Mac editing key sends to the CLI's input box, per dialect and keyboard protocol.
/// Every result goes out in one write: an Escape read on its own cancels, and so interrupts, a
/// running turn in Claude Code and Codex.
enum TerminalEditKeyEncoder {
    /// The most input-box rows one clear covers; the check after it takes what is left.
    static let maximumClearRows = 40

    private struct Spelling {
        let kitty: [UInt8]?
        let legacy: [UInt8]?
    }

    /// Cmd keeps its super modifier under the kitty protocol; without it the readline equivalents
    /// stand in. Home/End act on the visual row like Cmd+arrows; Ctrl+A/E would take the logical line.
    private static let superKeySpellings: [TerminalEditCommand: Spelling] = [
        .deleteToLineStart: Spelling(kitty: csi("127;9u"), legacy: [0x15]),
        .deleteWordBackward: Spelling(kitty: csi("127;3u"), legacy: [0x1B, 0x7F]),
        .deleteToLineEnd: Spelling(kitty: csi("3;9~"), legacy: [0x0B]),
        // Alt+Delete means "to the end of the line" there; the kitty Alt+D was never checked.
        .deleteWordForward: Spelling(kitty: nil, legacy: [0x1B, 0x64]),
        .moveToLineStart: Spelling(kitty: csi("1;9D"), legacy: csi("H")),
        .moveToLineEnd: Spelling(kitty: csi("1;9C"), legacy: csi("F")),
        .moveWordLeft: Spelling(kitty: csi("1;3D"), legacy: [0x1B, 0x62]),
        .moveWordRight: Spelling(kitty: csi("1;3C"), legacy: [0x1B, 0x66]),
        // Ctrl+_; the kitty Cmd+Z would type a "z".
        .undo: Spelling(kitty: csi("95;5u"), legacy: [0x1F]),
        // Plain Backspace deletes exactly Claude's selection, in both modes and during a turn.
        .deleteMouseSelection: Spelling(kitty: [0x7F], legacy: [0x7F]),
    ]

    /// Codex binds no Cmd key and no undo, and it matches modifiers exactly.
    private static let readlineSpellings: [TerminalEditCommand: Spelling] = [
        .deleteToLineStart: Spelling(kitty: csi("117;5u"), legacy: [0x15]),
        .deleteWordBackward: Spelling(kitty: csi("127;3u"), legacy: [0x1B, 0x7F]),
        .deleteToLineEnd: Spelling(kitty: csi("107;5u"), legacy: [0x0B]),
        .moveToLineStart: Spelling(kitty: csi("H"), legacy: csi("H")),
        .moveToLineEnd: Spelling(kitty: csi("F"), legacy: csi("F")),
        .moveWordLeft: Spelling(kitty: csi("1;3D"), legacy: [0x1B, 0x62]),
        .moveWordRight: Spelling(kitty: csi("1;3C"), legacy: [0x1B, 0x66]),
    ]

    /// nil lets the key through unchanged. `inputRows` only sizes `clearInput`.
    static func bytes(
        for command: TerminalEditCommand, dialect: TerminalEditDialect, kitty: Bool, inputRows: Int = 1,
    ) -> [UInt8]? {
        if command == .clearInput {
            return clear(rows: inputRows, dialect: dialect, kitty: kitty)
        }
        let spelling = switch dialect {
        case .superKeys: superKeySpellings[command]
        case .readline: readlineSpellings[command]
        }
        return kitty ? spelling?.kitty : spelling?.legacy
    }

    /// Empties a draft of `rows` visual rows from wherever the caret stands. Extra presses on an
    /// empty box do nothing in either dialect, so the counts err on the high side.
    static func clear(rows: Int, dialect: TerminalEditDialect, kitty: Bool) -> [UInt8] {
        let rows = min(max(rows, 1), maximumClearRows)
        switch dialect {
        case .superKeys:
            // End moves on to the end of the next row, so R presses reach the end of the draft;
            // each delete-to-line-start then empties a row or joins it to the one above.
            let end = kitty ? csi("1;9C") : csi("F")
            let kill: [UInt8] = kitty ? csi("127;9u") : [0x15]
            return repeated(end, rows) + repeated(kill, 2 * rows + 1)
        case .readline:
            // Ctrl+U empties back to the line start and there joins the line above; Ctrl+K does the
            // same forwards. Their single bytes also work under the kitty protocol and hold no Escape.
            let presses = 2 * rows + 2
            return repeated([0x15], presses) + repeated([0x0B], presses)
        }
    }

    private static func csi(_ body: String) -> [UInt8] {
        [0x1B, 0x5B] + Array(body.utf8)
    }

    private static func repeated(_ key: [UInt8], _ count: Int) -> [UInt8] {
        Array((0 ..< count).map { _ in key }.joined())
    }
}

extension TerminalEditKeyEncoder {
    /// Ctrl+C, Ctrl+D, Ctrl+L, Ctrl+S and Ctrl+X interrupt, quit, redraw, stash or start a chord;
    /// a lone Escape cancels; kitty Cmd+letter types the letter. No editing key may send them.
    static func containsForbidden(_ bytes: [UInt8]) -> Bool {
        if bytes.contains(where: [0x03, 0x04, 0x0C, 0x13, 0x18].contains) {
            return true
        }
        var index = 0
        while index < bytes.count {
            defer { index += 1 }
            guard bytes[index] == 0x1B else { continue }
            guard index + 1 < bytes.count, bytes[index + 1] != 0x1B else { return true }
            guard bytes[index + 1] == 0x5B else { continue }
            let parameters = bytes[(index + 2)...].prefix { !(0x40 ... 0x7E).contains($0) }
            let final = index + 2 + parameters.count
            guard final < bytes.count else { return true }
            if bytes[final] == 0x75, isForbiddenKittyKey(parameters) {
                return true
            }
            index = final
        }
        return false
    }

    private static func isForbiddenKittyKey(_ parameters: ArraySlice<UInt8>) -> Bool {
        let fields = parameters.split(separator: 0x3B, omittingEmptySubsequences: false)
        let key = fields.first.flatMap(leadingNumber) ?? 0
        let modifiers = fields.dropFirst().first.flatMap(leadingNumber) ?? 1
        let controlLetters: Set = [99, 100, 108, 115, 120]
        return key == 27 || (modifiers == 5 && controlLetters.contains(key))
            || (modifiers == 9 && (97 ... 122).contains(key))
    }

    /// The decimal number a kitty field starts with; sub-fields after ":" do not count.
    private static func leadingNumber(_ field: ArraySlice<UInt8>) -> Int? {
        let digits = field.prefix { (0x30 ... 0x39).contains($0) }
        return digits.isEmpty ? nil : digits.reduce(0) { $0 * 10 + Int($1 - 0x30) }
    }
}
