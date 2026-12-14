import CoreDomain
import Foundation
import PersistenceAPI
import SessionFeature

extension WorkspaceSession {
    func replacing(
        with launch: CodexSessionLaunch,
        id: SessionID? = nil,
        project targetProject: PersistedProject? = nil,
        handoffOrigin: PersistedHandoffOrigin? = nil,
        historyAccountID: AccountID? = nil,
        provider: RuntimeProviderID? = nil,
    ) -> WorkspaceSession {
        let inferredProvider = Self.inferProvider(accountID: launch.account.id)
        let preservesCodexFamily = inferredProvider == .codex && [.codex, .deepSeek, .xAI].contains(self.provider)
        let resolvedProvider = provider ?? (preservesCodexFamily ? self.provider : inferredProvider)
        return WorkspaceSession(
            id: id ?? self.id,
            threadID: launch.threadID,
            projectID: targetProject?.id ?? projectID,
            accountID: launch.account.id,
            historyAccountID: historyAccountID ?? self.historyAccountID,
            project: targetProject?.name ?? project,
            session: launch.title,
            account: launch.account.name,
            model: launch.model ?? "Standardmodell",
            reasoning: launch.reasoningEffort ?? reasoning,
            permissions: launch.permissions,
            memory: launch.memory,
            computerUsePolicy: computerUsePolicy,
            path: launch.workingDirectory.path,
            activity: .starting,
            instructions: launch.instructions,
            transcript: [
                .init(text: launch.threadID.map { "$ codex resume \($0)" } ?? "$ codex", tone: .accent),
                .init(text: String(localized: "› Session wird gestartet …", bundle: .main), tone: .primary),
            ],
            updatedAt: launch.lastActivityAt ?? Date(),
            lastActivityAt: launch.lastActivityAt ?? lastActivityAt,
            restoration: .none,
            handoffOrigin: handoffOrigin ?? self.handoffOrigin,
            provider: resolvedProvider,
        )
    }
}
