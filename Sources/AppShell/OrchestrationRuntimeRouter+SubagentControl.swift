import CoreDomain
import OrchestrationFeature

extension OrchestrationRuntimeRouter: OrchestrationSubagentInterrupting {
    public func interruptSubagent(
        for context: OrchestrationSessionContext, childThreadID: String,
    ) async throws -> Bool {
        guard await !(claude.manages(context.identity)),
              await !(cli.manages(context.identity)),
              let controller = codex as? any OrchestrationSubagentInterrupting
        else { throw OrchestrationError.notManaged }
        return try await controller.interruptSubagent(for: context, childThreadID: childThreadID)
    }
}

extension OrchestrationRuntimeRouter: OrchestrationTurnInterrupting {
    /// Only a Codex backend the Cockpit holds has a native turn interrupt; Claude and CLI tiles do not.
    public func interruptActiveTurn(
        for context: OrchestrationSessionContext, authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        guard await !(claude.manages(context.identity)),
              await !(cli.manages(context.identity)),
              let controller = codex as? any OrchestrationTurnInterrupting
        else { throw OrchestrationError.notManaged }
        return try await controller.interruptActiveTurn(for: context, authorize: authorize)
    }
}
