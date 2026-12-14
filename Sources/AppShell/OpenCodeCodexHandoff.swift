import CodexAPI
import CoreDomain
import SessionFeature

extension CockpitRootView {
    func handOpenCodeTileToCodex(
        _ source: WorkspaceSession, to target: SessionRuntimeTarget, effort _: String, context _: CodexHandoffContext,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        try await delegateRuntimeSwitch(source, to: target, policy: .interruptActiveTurn, authorize: authorize)
    }
}
