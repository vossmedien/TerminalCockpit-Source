import Foundation

/// Parses and validates a local rule manifest before any of it can reach the bundled rules.
/// Validation is deliberately whole-file: one invalid entry rejects the complete file.
enum ScreenStateRuleValidation {
    struct ParsedFile {
        let agent: String
        let entries: [ParsedEntry]
    }

    struct ParsedEntry {
        let id: String
        let rule: ScreenStateRule?
    }

    private struct ScreenStateRuleFile: Decodable {
        let version: Int
        let agent: String
        let rules: [ScreenStateRuleEntry]
    }

    private struct ScreenStateRuleEntry: Decodable {
        let id: String
        let state: ScreenAgentState?
        let priority: Int?
        let lines: Int?
        let all: [String]?
        let any: [String]?
        let anyLine: [String]?
        let not: [String]?
        let enabled: Bool?
    }

    private struct MatcherConfiguration {
        let priority: Int
        let lines: Int
        let all: [String]
        let any: [String]
        let anyLine: [String]
        let not: [String]
    }

    private static let maximumFileBytes = 64 * 1024
    private static let maximumRules = 100
    private static let maximumMatchers = 40
    private static let maximumTextLength = 200
    private static let maximumRegexLength = 300

    static func parse(data: Data, file: String) throws -> ParsedFile {
        guard data.count <= maximumFileBytes else {
            throw ScreenStateRuleFileError.tooLarge
        }
        let manifest = try JSONDecoder().decode(ScreenStateRuleFile.self, from: data)
        return try validate(manifest, file: file)
    }

    private static func validate(
        _ manifest: ScreenStateRuleFile, file: String,
    ) throws -> ParsedFile {
        guard manifest.version == 1 else {
            throw ScreenStateRuleFileError.unsupportedVersion(manifest.version)
        }
        guard isValidAgent(manifest.agent) else {
            throw ScreenStateRuleFileError.invalidAgent(manifest.agent)
        }
        guard !manifest.rules.isEmpty, manifest.rules.count <= maximumRules else {
            throw ScreenStateRuleFileError.tooManyRules
        }
        var seen = Set<String>()
        var entries: [ParsedEntry] = []
        for entry in manifest.rules {
            try entries.append(parsedEntry(entry, agent: manifest.agent, file: file, seen: &seen))
        }
        return ParsedFile(agent: manifest.agent, entries: entries)
    }

    private static func parsedEntry(
        _ entry: ScreenStateRuleEntry,
        agent: String,
        file: String,
        seen: inout Set<String>,
    ) throws -> ParsedEntry {
        guard isValidIdentifier(entry.id) else {
            throw ScreenStateRuleFileError.invalidID(entry.id)
        }
        guard seen.insert(entry.id).inserted else {
            throw ScreenStateRuleFileError.duplicateID(entry.id)
        }
        if entry.enabled == false {
            return ParsedEntry(id: entry.id, rule: nil)
        }
        guard let state = entry.state else {
            throw ScreenStateRuleFileError.missingState(entry.id)
        }
        let matchers = try matchers(for: entry)
        return ParsedEntry(id: entry.id, rule: ScreenStateRule(
            agent: agent,
            id: entry.id,
            state: state,
            priority: matchers.priority,
            lines: matchers.lines,
            all: matchers.all,
            any: matchers.any,
            anyLine: matchers.anyLine,
            not: matchers.not,
            source: .override(file: file),
        ))
    }

    private static func matchers(
        for entry: ScreenStateRuleEntry,
    ) throws -> MatcherConfiguration {
        let priority = entry.priority ?? 100
        guard (0 ... 2000).contains(priority) else {
            throw ScreenStateRuleFileError.invalidPriority(entry.id)
        }
        let lines = entry.lines ?? 12
        guard (1 ... 200).contains(lines) else {
            throw ScreenStateRuleFileError.invalidLineCount(entry.id)
        }
        let all = entry.all ?? []
        let any = entry.any ?? []
        let anyLine = entry.anyLine ?? []
        let not = entry.not ?? []
        guard !(all.isEmpty && any.isEmpty && anyLine.isEmpty) else {
            throw ScreenStateRuleFileError.noMatcher(entry.id)
        }
        guard all.count + any.count + anyLine.count + not.count <= maximumMatchers else {
            throw ScreenStateRuleFileError.tooManyMatchers(entry.id)
        }
        try validateTexts(all + any + not, id: entry.id)
        try validateRegexes(anyLine, id: entry.id)
        return MatcherConfiguration(
            priority: priority, lines: lines, all: all, any: any, anyLine: anyLine, not: not,
        )
    }

    private static func validateTexts(_ texts: [String], id: String) throws {
        for text in texts {
            guard !text.isEmpty, text.count <= maximumTextLength else {
                throw ScreenStateRuleFileError.invalidText(id)
            }
        }
    }

    private static func validateRegexes(_ patterns: [String], id: String) throws {
        for pattern in patterns {
            guard !pattern.isEmpty, pattern.count <= maximumRegexLength,
                  (try? Regex(pattern)) != nil
            else {
                throw ScreenStateRuleFileError.invalidRegex(id)
            }
        }
    }

    private static func isValidAgent(_ agent: String) -> Bool {
        agent.range(of: #"^[a-z0-9][a-z0-9_-]{0,31}$"#, options: .regularExpression) != nil
    }

    private static func isValidIdentifier(_ id: String) -> Bool {
        id.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$"#, options: .regularExpression) != nil
    }
}

private enum ScreenStateRuleFileError: LocalizedError {
    case tooLarge
    case unsupportedVersion(Int)
    case invalidAgent(String)
    case tooManyRules
    case invalidID(String)
    case duplicateID(String)
    case missingState(String)
    case invalidPriority(String)
    case invalidLineCount(String)
    case noMatcher(String)
    case tooManyMatchers(String)
    case invalidText(String)
    case invalidRegex(String)

    var errorDescription: String? {
        switch self {
        case .tooLarge:
            String(localized: "Die Regeldatei ist größer als 64 KB.", bundle: .main)
        case let .unsupportedVersion(version):
            String(localized: "Regeldatei-Version \(version) wird nicht unterstützt (erwartet 1).", bundle: .main)
        case let .invalidAgent(agent):
            String(localized: "Agent „\(agent)“ ist ungültig.", bundle: .main)
        case .tooManyRules:
            String(localized: "Die Regeldatei enthält mehr als 100 Regeln.", bundle: .main)
        case let .invalidID(id):
            String(localized: "Regel-ID „\(id)“ ist ungültig.", bundle: .main)
        case let .duplicateID(id):
            String(localized: "Regel-ID „\(id)“ kommt doppelt vor.", bundle: .main)
        case let .missingState(id):
            String(localized: "Regel „\(id)“ braucht einen Zustand.", bundle: .main)
        case let .invalidPriority(id):
            String(localized: "Regel „\(id)“ hat eine ungültige Priorität.", bundle: .main)
        case let .invalidLineCount(id):
            String(localized: "Regel „\(id)“ hat eine ungültige Zeilenzahl.", bundle: .main)
        case let .noMatcher(id):
            String(localized: "Regel „\(id)“ hat keinen Text- oder Zeilenmatcher.", bundle: .main)
        case let .tooManyMatchers(id):
            String(localized: "Regel „\(id)“ hat zu viele Matcher.", bundle: .main)
        case let .invalidText(id):
            String(localized: "Regel „\(id)“ enthält einen leeren oder zu langen Text.", bundle: .main)
        case let .invalidRegex(id):
            String(localized: "Regel „\(id)“ enthält einen ungültigen regulären Ausdruck.", bundle: .main)
        }
    }
}
