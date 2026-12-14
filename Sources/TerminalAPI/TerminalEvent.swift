import Foundation

/// Engine-neutral lifecycle and terminal-surface events.
public enum TerminalEvent: Equatable, Sendable {
    case started(processIdentifier: Int32)
    case outputChanged(sequence: Int)
    case resized(columns: Int, rows: Int)
    case titleChanged(String)
    case workingDirectoryChanged(String?)
    case terminated(exitCode: Int32?)
}
