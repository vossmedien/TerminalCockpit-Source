import CockpitInboxFeature
import Foundation
import MemoryFeature
import ProjectFeature

/// One helper binary for the Cockpit's MCP servers: the delegation tools when an inbox is given,
/// otherwise the approved memory pack.
@main
enum TerminalCockpitMemoryServerMain {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let memoryStatus = arguments.first == MemoryStampCommand.name
            ? MemoryStampCommand.run(Array(arguments.dropFirst()))
            : nil
        if let status = memoryStatus ?? helperCommandStatus(arguments) {
            exit(status)
        }
        let environment = ProcessInfo.processInfo.environment
        if runDelegationServer(environment) {
            return
        }
        guard let rootPath = environment["TERMINAL_COCKPIT_MEMORY_ROOT"] else { return }
        let packRoot = URL(fileURLWithPath: rootPath, isDirectory: true)
        guard let repository = try? MemoryPackRepository(
            root: packRoot,
            coversRoot: MemoryCoversStamper.repositoryRoot(forPackRoot: packRoot),
        ) else { return }
        MemoryMCPServer(repository: repository).run()
    }

    /// The one-shot helper commands by their first argument.
    private static let helperCommands: [String: @Sendable ([String]) -> Int32] = [
        BulkGoalResumeCommand.name: { BulkGoalResumeCommand.run($0) },
        RuntimeSwitchCommand.name: { RuntimeSwitchCommand.run($0) },
        SessionGoalCommand.name: { SessionGoalCommand.run($0) },
        SessionProjectMoveCommand.name: { SessionProjectMoveCommand.run($0) },
        SessionStopCommand.name: { SessionStopCommand.run($0) },
        "session-close": { SessionStopCommand.run($0, closesTile: true) },
        "session-resume-goal": { SessionReopenCommand.run($0, resumesGoal: true) },
        SessionReopenCommand.name: { SessionReopenCommand.run($0) },
        LaunchHoldCommand.name: { LaunchHoldCommand.run($0) },
        ReleaseRunCommand.name: { ReleaseRunCommand.run($0) },
        ReleaseGateCommand.name: { ReleaseGateCommand.run($0) },
        DeliveredRevisionCommand.name: { DeliveredRevisionCommand.run($0) },
        ExternalInstallDeliveryCommand.name: { ExternalInstallDeliveryCommand.run($0) },
        TaskArtifactCleanupCommand.name: { TaskArtifactCleanupCommand.run($0) },
    ]

    /// Exit status of a one-shot helper command, or nil when the arguments start a server.
    private static func helperCommandStatus(_ arguments: [String]) -> Int32? {
        guard let name = arguments.first, let command = helperCommands[name] else { return nil }
        return command(Array(arguments.dropFirst()))
    }

    /// Runs the delegation tools when the Cockpit passed an inbox; false leaves the memory pack in charge.
    private static func runDelegationServer(_ environment: [String: String]) -> Bool {
        guard let inbox = environment[DelegationInbox.environmentKey], !inbox.isEmpty else { return false }
        DelegationMCPServer(
            inbox: DelegationInbox(directory: URL(fileURLWithPath: inbox, isDirectory: true)),
            sessionID: environment[DelegationInbox.sessionKey],
            accountID: environment[DelegationInbox.accountKey],
            coordinatorSourceID: environment[DelegationInbox.coordinatorSourceKey],
        ).run()
        return true
    }
}
