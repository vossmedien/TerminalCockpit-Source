import Foundation

/// The relay of a session on another Mac (ADR 0063): commands the app registered for that session
/// (its MCP tools, hooks, status line) run on the app's Mac, and `TerminalCockpitPTYHost relay <name>`
/// stands in for them next to the remote process. The first frame names the command; after an
/// accepting reply, `.input` frames carry stdin (an empty one is end of input), `.output` frames
/// stdout, and one `.exit` frame the command's wait status.
public enum HostRelay {
    /// Path of the relay socket on the remote Mac (the reverse tunnel's listening end).
    public static let socketVariable = "TERMINAL_COCKPIT_RELAY_SOCKET"
    /// Random per session; selects that session's registered commands and nothing else.
    public static let tokenVariable = "TERMINAL_COCKPIT_RELAY_TOKEN"
    /// The remote helper itself, so scripts on the remote Mac (a Git hook) can call the relay.
    public static let executableVariable = "TERMINAL_COCKPIT_RELAY_EXECUTABLE"
    /// Names the app answers itself instead of starting a registered command.
    public static let syncName = "cockpit-sync"

    /// A name is short and plain, so it can never smuggle a path or an argument.
    public static func isValidName(_ name: String) -> Bool {
        (1 ... 64).contains(name.utf8.count)
            && name.unicodeScalars.allSatisfy {
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_")
            }
    }
}

public struct HostRelayRequest: Codable, Equatable, Sendable {
    public var token: String
    public var name: String

    public init(token: String, name: String) {
        self.token = token
        self.name = name
    }
}

public struct HostRelayResponse: Codable, Equatable, Sendable {
    public var error: String?

    public init(error: String? = nil) {
        self.error = error
    }
}
