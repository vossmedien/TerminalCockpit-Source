import Foundation

/// An open provider identifier. New providers plug in with a new value; nothing in the domain
/// switches over a closed list of providers.
public struct RuntimeProviderID: RawRepresentable, Hashable, Codable, Sendable, ExpressibleByStringLiteral,
    CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue.lowercased()
    }

    public init(stringLiteral value: String) {
        self.init(rawValue: value)
    }

    public init(from decoder: Decoder) throws {
        try self.init(rawValue: decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String {
        rawValue
    }

    /// OpenAI models through the Codex CLI.
    public static let codex: Self = "codex"
    /// Claude Code, the native Claude CLI.
    public static let claude: Self = "claude"
    /// DeepSeek models through the Codex CLI.
    public static let deepSeek: Self = "deepseek"
    /// xAI models through the Codex CLI.
    public static let xAI: Self = "xai"
    /// Free models through the OpenCode CLI, for worker sessions only (ADR 0039).
    public static let openCode: Self = "opencode"
    /// Google AI models through the Antigravity CLI (`agy`, ADR 0072).
    public static let antigravity: Self = "antigravity"
}

/// Where a session should run: provider, account, model and reasoning effort. The one target of
/// every model, account or provider switch.
public struct SessionRuntimeTarget: Hashable, Codable, Sendable {
    public var provider: RuntimeProviderID
    public var accountID: AccountID
    public var model: String
    public var reasoningEffort: String?

    public init(provider: RuntimeProviderID, accountID: AccountID, model: String, reasoningEffort: String? = nil) {
        self.provider = provider
        self.accountID = accountID
        self.model = model
        self.reasoningEffort = reasoningEffort
    }
}

/// What a switch from one target to another means; derived, never chosen by hand.
public enum RuntimeSwitchKind: Equatable, Sendable {
    /// Nothing changes.
    case none
    /// Same provider and account: the same thread continues with another model or effort.
    case model
    /// Same provider, another account: the thread moves, or a new session takes over.
    case account
    /// Another provider: a handover carries goal, plan and recent history.
    case provider

    public init(from current: SessionRuntimeTarget, to target: SessionRuntimeTarget) {
        if current.provider != target.provider {
            self = .provider
        } else if current.accountID != target.accountID {
            self = .account
        } else if current.model != target.model || current.reasoningEffort != target.reasoningEffort {
            self = .model
        } else {
            self = .none
        }
    }
}
