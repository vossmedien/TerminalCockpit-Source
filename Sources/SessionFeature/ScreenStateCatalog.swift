import Foundation

/// What an agent CLI's screen says it is doing, for tiles without a protocol, hook or transcript
/// that could say so. A fallback only: it never overrides a report of the agent itself.
public enum ScreenAgentState: String, Codable, Equatable, Sendable {
    case working
    case blocked
    case idle
    case unknown
}

/// Where a matching rule came from. Bundled rules ship with the app; an override is a validated,
/// read-only local file that can replace or remove one bundled rule without a new app build.
public enum ScreenStateRuleSource: Equatable, Sendable {
    case bundled
    case override(file: String)

    public var label: String {
        switch self {
        case .bundled: "gebündelt"
        case let .override(file): file
        }
    }
}

/// The matching rule and its outcome, so the tile can explain which pattern decided.
public struct ScreenStateMatch: Equatable, Sendable {
    public let state: ScreenAgentState
    public let rule: String
    public let source: ScreenStateRuleSource

    public init(
        state: ScreenAgentState, rule: String, source: ScreenStateRuleSource = .bundled,
    ) {
        self.state = state
        self.rule = rule
        self.source = source
    }

    public static let unknown = Self(state: .unknown, rule: "")
}

/// One pattern over the bottom of the screen. Text checks ignore case.
public struct ScreenStateRule: Sendable {
    public let agent: String
    public let id: String
    public let state: ScreenAgentState
    public let priority: Int
    /// How many non-empty lines from the bottom the rule looks at.
    public let lines: Int
    public var all: [String] = []
    public var any: [String] = []
    /// At least one line matches one of these regular expressions.
    public var anyLine: [String] = []
    public var not: [String] = []
    public let source: ScreenStateRuleSource

    public init(
        agent: String, id: String, state: ScreenAgentState, priority: Int, lines: Int,
        all: [String] = [], any: [String] = [], anyLine: [String] = [], not: [String] = [],
        source: ScreenStateRuleSource = .bundled,
    ) {
        self.agent = agent
        self.id = id
        self.state = state
        self.priority = priority
        self.lines = lines
        self.all = all
        self.any = any
        self.anyLine = anyLine
        self.not = not
        self.source = source
    }
}

/// Versioned patterns over the live screen (ADR 0028, P5). The rules follow the agent detection
/// manifests of herdr (https://github.com/herdrdev/herdr, `distribution/agent-detection`,
/// Apache License 2.0), reduced to plain text and line checks; see docs/THIRD_PARTY_NOTICES.md.
public enum ScreenStateCatalog {
    public static let version = 1

    /// The highest-priority rule that matches; `.unknown` when none does. With an `agent`, only
    /// its own and the generic rules count.
    public static func classify(
        _ screen: String,
        agent: String? = nil,
        rules: [ScreenStateRule] = ScreenStateRules.all,
    ) -> ScreenStateMatch {
        let lines = screen.split(whereSeparator: \.isNewline)
            .map { String($0) }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let candidates = rules
            .filter { agent == nil || $0.agent == agent || $0.agent == "generic" }
            .sorted { $0.priority > $1.priority }
        for rule in candidates where matches(rule, lines: lines) {
            return ScreenStateMatch(
                state: rule.state, rule: "\(rule.agent).\(rule.id)", source: rule.source,
            )
        }
        return .unknown
    }

    static func matches(_ rule: ScreenStateRule, lines: [String]) -> Bool {
        let region = Array(lines.suffix(rule.lines))
        let text = region.joined(separator: "\n").lowercased()
        guard rule.all.allSatisfy({ text.contains($0.lowercased()) }),
              rule.any.isEmpty || rule.any.contains(where: { text.contains($0.lowercased()) }),
              !rule.not.contains(where: { text.contains($0.lowercased()) })
        else { return false }
        guard !rule.anyLine.isEmpty else { return true }
        let expressions = rule.anyLine.compactMap(CompiledPatterns.shared.regex)
        return region.contains { line in expressions.contains { line.firstMatch(of: $0) != nil } }
    }
}

/// Classification runs from view bodies and per-session loops; each pattern is compiled once.
/// The rule set is fixed and small, so the cache never needs eviction.
private final class CompiledPatterns: @unchecked Sendable {
    static let shared = CompiledPatterns()
    private let lock = NSLock()
    private var compiled: [String: Regex<AnyRegexOutput>?] = [:]

    func regex(_ pattern: String) -> Regex<AnyRegexOutput>? {
        lock.withLock {
            if let known = compiled[pattern] {
                return known
            }
            let regex = try? Regex(pattern).ignoresCase()
            compiled[pattern] = regex
            return regex
        }
    }
}
