import Foundation

/// Transient text and the exact timestamp of a complete native user-message record.
/// This is input evidence, not a question identity or proof that a question was resolved.
public struct CodexNativeUserInput: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let date: Date
    public let text: String

    public init(date: Date, text: String) {
        self.date = date
        self.text = text
    }

    /// Ordinary diagnostics reveal the timestamp, never the user's input text.
    public var description: String {
        "CodexNativeUserInput(date: \(date.timeIntervalSince1970))"
    }

    public var debugDescription: String {
        description
    }
}
