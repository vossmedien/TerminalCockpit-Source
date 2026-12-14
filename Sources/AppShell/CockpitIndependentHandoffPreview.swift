import CodexAPI
import CoreDomain
import SessionFeature

extension CockpitRootView {
    func independentSnapshot(
        _ source: WorkspaceSession, request: PendingSessionHandoff, target: SessionRuntimeTarget,
        preview: RuntimeSwitchPreview?,
    ) async throws -> (context: CodexHandoffContext, archivePath: String) {
        guard let preview
        else { return try await independentHandoffContext(from: source, reference: request.reference) }
        if source.isClaudeSession {
            try await waitForClaudeHandoffSnapshot(source)
        } else if let commands = sessionCommands, let reference = request.reference {
            try await commands.waitForHandoffPreview(reference)
        }
        try await validateRuntimeSwitchPreview(
            preview, source: source, target: target, options: .init(copiesToNewSession: true),
        )
        return (preview.context, preview.archivePath)
    }
}
