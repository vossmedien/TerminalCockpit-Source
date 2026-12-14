import os

/// Unified-log trail of the coordinator's decisions (`log show --predicate 'category == "orchestration"'`),
/// without session content: ids, counts and error descriptions only.
enum OrchestrationLog {
    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "orchestration")
}
