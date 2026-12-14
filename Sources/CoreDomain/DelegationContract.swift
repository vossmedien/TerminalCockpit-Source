import Foundation

/// What a worker is held to: when it is done, what it may change, what it must leave alone, how
/// much checking is enough and when it stops. Every delegation carries one.
public struct DelegationContract: Codable, Equatable, Sendable {
    public var acceptanceCriteria: [String]
    /// Files or folders the worker owns; it changes nothing outside them.
    public var ownedFiles: [String]
    public var nonGoals: [String]
    /// Set by the Cockpit from the task's risk when the requester leaves it open.
    public var checkBudget: String?
    public var stopCondition: String
    /// Files the lead names as required reading beside the owned files; nil when none (old receipts).
    public var contextFiles: [String]?
    /// Interfaces this worker delivers, one "Name: Form/Bedeutung" line each; nil when none (old receipts).
    public var provides: [String]?
    /// Interfaces this worker expects from others, same line format; nil when none.
    public var requires: [String]?
    /// Execution mode: `.single` (default, Mode B) or `.swarmWave` (Mode A, internal parallel worktrees).
    public var executionMode: DelegationExecutionMode?
    /// Native agent mode (`plan`, `teamwork`, `goal`, `standard`), nil when omitted.
    public var agentMode: NativeAgentMode?

    enum CodingKeys: String, CodingKey {
        case acceptanceCriteria = "abnahme", ownedFiles = "dateien", nonGoals = "nicht_ziele"
        case checkBudget = "pruefbudget", stopCondition = "stopp", contextFiles = "kontext"
        case provides = "bietet", requires = "braucht", executionMode = "modus", agentMode = "agent_mode"
    }

    /// The closing line every worker report ends with, so the lead sees what was left out.
    public static let reportClosingInstruction = "Schließe die Zusammenfassung mit genau einer Zeile "
        + "„übersprungen: … / ungeprüft: … / Risiko: …“ (jeweils „keine“, wenn nichts zutrifft). "
        + testRecordInstruction + " " + visualRecordInstruction

    /// TC#344: a conditional follow-up step is a report line the Cockpit turns into a board ticket (`BoardFollowUps`).
    public static let followUpInstruction = "Jeder bedingte Folgeschritt steht als eigene Zeile "
        + "„Folgeschritt: <was> | wenn: <#Ticket oder https://…> | Dateien: <Pfade>“ in der Zusammenfassung; "
        + "das Cockpit legt daraus ein Board-Ticket an und startet es, sobald die Bedingung erfüllt ist. "
        + "Ist der Schritt Voraussetzung eines Tickets, steht „wenn: Voraussetzung für #N“ (TC#392)."

    /// The line a report carries per test or gate run; the Cockpit matches its commit to the branch HEAD.
    public static let testRecordPrefix = "Testbeleg:"
    public static let testRecordInstruction = "Für jeden ausgeführten Test/Gate davor eine Zeile "
        + "„\(testRecordPrefix) <Befehl> | <Ergebnis> | <Commit-SHA des geprüften Stands>“."

    /// The line a report carries per inspected UI journey; the Cockpit asks for it when UI files changed.
    public static let visualRecordPrefix = "Sichtbeleg:"
    public static let visualRecordInstruction = "Bei geänderter Oberfläche je angesehener Reise eine Zeile "
        + "„\(visualRecordPrefix) <Journey> | <Kandidat/Build> | <Ergebnis>“."

    public init(
        acceptanceCriteria: [String], ownedFiles: [String], nonGoals: [String] = [], checkBudget: String? = nil,
        stopCondition: String, contextFiles: [String] = [], provides: [String] = [], requires: [String] = [],
        executionMode: DelegationExecutionMode? = nil, agentMode: NativeAgentMode? = nil,
    ) {
        let provided = Self.interfaces(provides), required = Self.interfaces(requires)
        self.provides = provided.isEmpty ? nil : provided
        self.requires = required.isEmpty ? nil : required
        self.executionMode = executionMode; self.agentMode = agentMode
        let context = Self.cleaned(contextFiles)
        self.contextFiles = context.isEmpty ? nil : context
        self.acceptanceCriteria = Self.cleaned(acceptanceCriteria)
        self.ownedFiles = Self.cleaned(ownedFiles)
        self.nonGoals = Self.cleaned(nonGoals)
        self.checkBudget = checkBudget.flatMap { Self.cleaned([$0]).first }
        self.stopCondition = stopCondition.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            acceptanceCriteria: values.decodeIfPresent([String].self, forKey: .acceptanceCriteria) ?? [],
            ownedFiles: values.decodeIfPresent([String].self, forKey: .ownedFiles) ?? [],
            nonGoals: values.decodeIfPresent([String].self, forKey: .nonGoals) ?? [],
            checkBudget: values.decodeIfPresent(String.self, forKey: .checkBudget),
            stopCondition: values.decodeIfPresent(String.self, forKey: .stopCondition) ?? "",
            contextFiles: values.decodeIfPresent([String].self, forKey: .contextFiles) ?? [],
            provides: values.decodeIfPresent([String].self, forKey: .provides) ?? [],
            requires: values.decodeIfPresent([String].self, forKey: .requires) ?? [],
            executionMode: values.decodeIfPresent(DelegationExecutionMode.self, forKey: .executionMode),
            agentMode: values.decodeIfPresent(NativeAgentMode.self, forKey: .agentMode),
        )
    }

    /// The parts a plan must name before a worker starts; empty when complete.
    public var missingFields: [String] {
        [
            acceptanceCriteria.isEmpty ? "Abnahmekriterien" : nil,
            ownedFiles.isEmpty ? "eigene Dateien" : nil,
            stopCondition.isEmpty ? "Stop-Bedingung" : nil,
        ].compactMap(\.self)
    }

    /// Fills what this plan leaves open from `other` (e.g. the requesting session's contract).
    public func completed(with other: DelegationContract?) -> DelegationContract {
        guard let other else { return self }
        return DelegationContract(
            acceptanceCriteria: acceptanceCriteria.isEmpty ? other.acceptanceCriteria : acceptanceCriteria,
            ownedFiles: ownedFiles.isEmpty ? other.ownedFiles : ownedFiles,
            nonGoals: nonGoals.isEmpty ? other.nonGoals : nonGoals,
            checkBudget: checkBudget ?? other.checkBudget,
            stopCondition: stopCondition.isEmpty ? other.stopCondition : stopCondition,
            contextFiles: contextFiles ?? other.contextFiles ?? [],
            provides: provides ?? other.provides ?? [], requires: requires ?? other.requires ?? [],
            executionMode: executionMode ?? other.executionMode,
            agentMode: agentMode ?? other.agentMode,
        )
    }

    /// Whether two workers could write the same file: a shared path, one inside the other's folder,
    /// or overlapping glob patterns (`*` within a path segment, `**` across zero or more directories).
    public static func overlapping(_ lhs: [String], _ rhs: [String]) -> [String] {
        lhs.filter { left in rhs.contains { pathsOverlap(left, $0) } }
    }

    private static func pathsOverlap(_ rawLeft: String, _ rawRight: String) -> Bool {
        let leftDevice = deviceResourceName(rawLeft), rightDevice = deviceResourceName(rawRight)
        if leftDevice != nil || rightDevice != nil {
            return leftDevice != nil && leftDevice == rightDevice
        }
        let left = normalizedPath(rawLeft), right = normalizedPath(rawRight)
        if left.isEmpty || right.isEmpty || left == "." || right == "." {
            return true
        }
        if !left.contains("*"), !right.contains("*") {
            return left == right || left.hasPrefix(right + "/") || right.hasPrefix(left + "/")
        }
        let leftSegments = globSegments(
            left, trailingSlash: rawLeft.trimmingCharacters(in: .whitespaces).hasSuffix("/"),
        )
        let rightSegments = globSegments(
            right, trailingSlash: rawRight.trimmingCharacters(in: .whitespaces).hasSuffix("/"),
        )
        return patternsOverlap(leftSegments, rightSegments, wildcard: "**", same: singleSegmentOverlap)
    }

    private static func normalizedPath(_ raw: String) -> String {
        var normalized = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).lowercased()
        while normalized.hasPrefix("./") {
            normalized.removeFirst(2)
            normalized = normalized.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        }
        return normalized
    }

    /// Normalizes a path or glob into `/`-separated segments. A literal folder (trailing `/` or last
    /// segment without a dot) carries a trailing `**` so it intersects globs matching files inside it;
    /// a literal file path (like `Sources/AppShell/CONTEXT.md`) matches only itself.
    private static func globSegments(_ normalized: String, trailingSlash: Bool) -> [String] {
        let hasWildcard = normalized.contains("*")
        var segments: [String] = []
        for part in normalized.split(separator: "/", omittingEmptySubsequences: true) {
            let segment = part == "**" ? "**" : collapseStars(String(part))
            if segment != "**" || segments.last != "**" {
                segments.append(segment)
            }
        }
        let isFolder = !hasWildcard && (trailingSlash || segments.last?.contains(".") == false)
        let pattern = isFolder ? segments + ["**"] : segments
        return pattern.isEmpty ? ["**"] : pattern
    }

    private static func collapseStars(_ segment: String) -> String {
        var result = ""
        for char in segment where !(char == "*" && result.last == "*") {
            result.append(char)
        }
        return result
    }

    /// True iff one concrete sequence is matched by both patterns: `wildcard` stands for any run of elements
    /// (`**` of path segments, `*` of characters), `same` decides two other elements.
    private static func patternsOverlap<Element: Equatable>(
        _ lhs: [Element], _ rhs: [Element], wildcard: Element, same: (Element, Element) -> Bool,
    ) -> Bool {
        let rows = lhs.count, cols = rhs.count
        var dp = Array(repeating: Array(repeating: false, count: cols + 1), count: rows + 1)
        dp[rows][cols] = true
        for row in stride(from: rows, through: 0, by: -1) {
            for col in stride(from: cols, through: 0, by: -1) where !(row == rows && col == cols) {
                if row < rows, lhs[row] == wildcard {
                    dp[row][col] = dp[row + 1][col] || (col < cols && dp[row][col + 1])
                } else if col < cols, rhs[col] == wildcard {
                    dp[row][col] = dp[row][col + 1] || (row < rows && dp[row + 1][col])
                } else if row < rows, col < cols {
                    dp[row][col] = same(lhs[row], rhs[col]) && dp[row + 1][col + 1]
                }
            }
        }
        return dp[0][0]
    }

    /// True iff there exists a single path segment matched by both `*`-glob patterns.
    private static func singleSegmentOverlap(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs || lhs == "*" || rhs == "*" {
            return true
        }
        if !lhs.contains("*"), !rhs.contains("*") {
            return false
        }
        return patternsOverlap(Array(lhs), Array(rhs), wildcard: "*", same: ==)
    }

    /// The name of an interface line "Name: Form/Bedeutung": the text before the first colon, or the whole line.
    public static func interfaceName(_ line: String) -> String {
        let name = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return name.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "`")))
    }

    /// Ceiling: at most `maxInterfaces` lines of `maxInterfaceLength` characters; a plan needing more
    /// splits the work or points to a file in `context_files`.
    public static let maxInterfaces = 12, maxInterfaceLength = 200

    private static func interfaces(_ values: [String]) -> [String] {
        cleaned(values).filter { !interfaceName($0).isEmpty }.prefix(maxInterfaces).map {
            String($0.prefix(maxInterfaceLength))
        }
    }

    private static func cleaned(_ values: [String]) -> [String] {
        values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}

public extension DelegationContract {
    static let deviceResourcePrefix = "device:"
    /// Normalized device name for an explicit `device:<name>` resource in `owned_files` (TC#245).
    static func deviceResourceName(_ entry: String) -> String? {
        let lowered = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lowered.hasPrefix(deviceResourcePrefix) else { return nil }
        let name = String(lowered.dropFirst(deviceResourcePrefix.count))
        let invalid = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/\\*?"))
        return !name.isEmpty && name.rangeOfCharacter(from: invalid) == nil ? name : nil
    }

    /// Explicit `device:<name>` resources claimed by both sides (case-insensitive on the device name).
    static func overlappingDevices(_ lhs: [String], _ rhs: [String]) -> [String] {
        let right = Set(rhs.compactMap(deviceResourceName))
        return right.isEmpty ? [] : lhs.filter { deviceResourceName($0).map(right.contains) == true }
    }

    /// TC#387: action classes a note asks of a worker that its non_goals name (a hint, never a refusal); a hyphenated
    /// word counts by its last part; a negation 3 words before or 1 after it in its clause asks nothing (unless
    /// the clause says „vergessen“ or „vergiss“).
    static func nonGoalConflicts(in note: String, nonGoals: [String]?) -> [String] {
        actions(in: note, asked: true).intersection(actions(in: (nonGoals ?? []).joined(separator: "."))).sorted()
    }

    private static let roots = [
        "deploy": "deploy", "install": "install", "merge": "merg", "push": "push", "release": "releas",
    ]
    private static let negations: Set = ["nicht", "kein", "keine", "keinen", "keinem", "keiner", "nie", "no", "not"]
    private static func actions(in text: String, asked: Bool = false) -> Set<String> {
        text.lowercased().split(whereSeparator: { ".,;:!?\n".contains($0) }).reduce(into: []) { found, clause in
            let words = clause.split { !$0.isLetter && !$0.isNumber && $0 != "-" }.map(String.init)
            let forgets = words.contains { $0.hasPrefix("vergess") || $0.hasPrefix("vergiss") }
            for (index, word) in words.enumerated() {
                let head = word.split(separator: "-").last ?? ""
                let near = words[max(0, index - 3) ..< min(words.count, index + 2)]
                guard !asked || forgets || !near.contains(where: negations.contains) else { continue }
                found.formUnion(roots.filter { head.hasPrefix($0.value) || head.hasPrefix("ge" + $0.value) }.keys)
            }
        }
    }
}

/// How a delegated piece of work ended; a worker reports exactly one.
public enum DelegationOutcome: String, Codable, CaseIterable, Sendable {
    case success = "erfolg"
    case failure = "fehler"
    case timeout = "zeitueberschreitung"
    case cancelled = "abbruch"

    /// Also accepts the English words a model may use.
    public init?(reported: String) {
        let text = reported.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let aliases: [String: DelegationOutcome] = [
            "success": .success, "done": .success, "failure": .failure, "failed": .failure, "error": .failure,
            "timeout": .timeout, "zeitüberschreitung": .timeout, "cancelled": .cancelled, "canceled": .cancelled,
            "aborted": .cancelled,
        ]
        guard let outcome = DelegationOutcome(rawValue: text) ?? aliases[text] else { return nil }
        self = outcome
    }

    public var title: String {
        switch self {
        case .success: "Erfolg"
        case .failure: "Fehler"
        case .timeout: "Zeitüberschreitung"
        case .cancelled: "Abbruch"
        }
    }
}

/// How demanding a delegated piece of work is; the Cockpit maps it to a worker model and effort
/// from data (ADR 0025), and an explicit model or effort of the requester still wins.
public enum DelegationTaskClass: String, Codable, CaseIterable, Sendable {
    case mechanical, routine, demanding
}
