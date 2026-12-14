import Foundation

/// Tokens as the provider reports them, with cached input kept apart: cache reads cost a
/// fraction of fresh input and must not be mixed into it.
public struct TokenUsage: Codable, Equatable, Sendable {
    /// Fresh, uncached input.
    public var input: Int
    /// Input read from the provider's prompt cache.
    public var cachedInput: Int
    /// Input written to the prompt cache (Claude's cache creation).
    public var cacheWrite: Int
    public var output: Int

    public static let zero = TokenUsage()

    public init(input: Int = 0, cachedInput: Int = 0, cacheWrite: Int = 0, output: Int = 0) {
        self.input = max(0, input)
        self.cachedInput = max(0, cachedInput)
        self.cacheWrite = max(0, cacheWrite)
        self.output = max(0, output)
    }

    public var total: Int {
        input + cachedInput + cacheWrite + output
    }

    public var isEmpty: Bool {
        total == 0
    }

    public static func + (lhs: TokenUsage, rhs: TokenUsage) -> TokenUsage {
        TokenUsage(
            input: lhs.input + rhs.input, cachedInput: lhs.cachedInput + rhs.cachedInput,
            cacheWrite: lhs.cacheWrite + rhs.cacheWrite, output: lhs.output + rhs.output,
        )
    }

    public static func += (lhs: inout TokenUsage, rhs: TokenUsage) {
        lhs.input += rhs.input
        lhs.cachedInput += rhs.cachedInput
        lhs.cacheWrite += rhs.cacheWrite
        lhs.output += rhs.output
    }

    /// The increase from `earlier` to this cumulative total; a reset counter yields zero, not a negative.
    public func since(_ earlier: TokenUsage) -> TokenUsage {
        guard input >= earlier.input, cachedInput >= earlier.cachedInput, cacheWrite >= earlier.cacheWrite,
              output >= earlier.output
        else { return .zero }
        return TokenUsage(
            input: input - earlier.input, cachedInput: cachedInput - earlier.cachedInput,
            cacheWrite: cacheWrite - earlier.cacheWrite, output: output - earlier.output,
        )
    }

    /// "12.345 Tokens (8.000 gecacht)"
    public var summary: String {
        let cached = cachedInput > 0 ? " (\(Self.format(cachedInput)) gecacht)" : ""
        return "\(Self.format(total)) Tokens\(cached)"
    }

    public static func format(_ value: Int) -> String {
        value.formatted(.number.grouping(.automatic).locale(Locale(identifier: "de_DE")))
    }
}

/// One coordinator call: what it was for, the model that actually answered and what it used.
public struct OrchestratorCallRecord: Codable, Equatable, Sendable, Identifiable {
    public enum Purpose: String, Codable, Sendable {
        case assessment = "bewertung"
        case chat
        case sessionRequest = "anfrage"
    }

    public static let maximumStored = 200

    public let id: UUID
    public let date: Date
    public let purpose: Purpose
    public let model: String
    /// Ran on the stronger model because of an escalation or repeated failures.
    public let escalated: Bool
    public let usage: TokenUsage

    public init(
        id: UUID = UUID(), date: Date = Date(), purpose: Purpose, model: String, escalated: Bool, usage: TokenUsage,
    ) {
        self.id = id
        self.date = date
        self.purpose = purpose
        self.model = model
        self.escalated = escalated
        self.usage = usage
    }
}
