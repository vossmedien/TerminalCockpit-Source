import Foundation

/// A Mac text-editing shortcut meant for the input box of the CLI running in a terminal tile.
public enum TerminalEditCommand: String, CaseIterable, Sendable {
    case deleteToLineStart
    case deleteWordBackward
    case deleteToLineEnd
    case deleteWordForward
    case moveToLineStart
    case moveToLineEnd
    case moveWordLeft
    case moveWordRight
    case undo
    /// Empties the whole draft, every row of it, without interrupting a running turn.
    case clearInput
    /// Deletes a selection the CLI made itself from the mouse with plain Backspace; its own
    /// modified deletes act at the caret instead, and typing or pasting would not replace it.
    case deleteMouseSelection
}

/// Which editing keys an input box understands. The provider catalog declares it; the terminal
/// adapter knows only the dialects, never the providers behind them.
public enum TerminalEditDialect: String, Sendable {
    /// Takes Cmd as its own (super) modifier in the kitty keyboard protocol; Ctrl+_ undoes.
    case superKeys
    /// Readline control keys and Home/End only; Cmd keys and undo mean nothing to it.
    case readline
}

/// The editing keys a session's CLI gets and how they are spelled for it.
public struct TerminalInputEditProfile: Equatable, Sendable {
    public let dialect: TerminalEditDialect
    public let commands: Set<TerminalEditCommand>

    public init(dialect: TerminalEditDialect, commands: Set<TerminalEditCommand>) {
        self.dialect = dialect
        self.commands = commands
    }
}

/// The program's current screen and where its cursor stands on it, rows counted from the top.
public struct TerminalCaretSnapshot: Equatable, Sendable {
    public let screen: String
    public let row: Int
    public let column: Int

    public init(screen: String, row: Int, column: Int) {
        self.screen = screen
        self.row = row
        self.column = column
    }
}

/// The input box the caret stands in: which keys it takes, its screen rows and whether it holds
/// a draft. Without one, every key reaches the program exactly as the terminal encodes it.
public struct TerminalInputEditContext: Equatable, Sendable {
    public let profile: TerminalInputEditProfile
    public let inputRows: Range<Int>
    public let hasDraft: Bool

    public init(profile: TerminalInputEditProfile, inputRows: Range<Int>, hasDraft: Bool) {
        self.profile = profile
        self.inputRows = inputRows
        self.hasDraft = hasDraft
    }
}
