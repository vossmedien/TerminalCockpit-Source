import Foundation
import PersistenceAPI

extension WorkspaceSession {
    /// Every session is saved with its binding, also one whose native thread a provider change
    /// dropped: its next start opens a fresh session on the saved provider, account and model.
    var savedReference: PersistedSessionReference {
        PersistedSessionReference(
            id: id,
            projectID: projectID,
            accountID: accountID,
            historyAccountID: historyAccountID,
            threadID: threadID,
            name: session,
            model: model == "Standardmodell" ? nil : model,
            reasoning: reasoning == "Standard" ? nil : reasoning,
            permissions: permissions,
            memory: memory,
            computerUsePolicy: computerUsePolicy,
            workingDirectory: path,
            updatedAt: updatedAt,
            lastActivityAt: lastActivityAt,
            handoffOrigin: handoffOrigin,
        )
    }

    /// A binding that can be resumed, transferred or moved natively; a session without a thread has none.
    var persistedReference: PersistedSessionReference? {
        threadID == nil ? nil : savedReference
    }

    func withRestorationFailure(_ failure: WorkspaceRestorationFailure) -> WorkspaceSession {
        WorkspaceSession(
            id: id,
            threadID: threadID,
            projectID: projectID,
            accountID: accountID,
            historyAccountID: historyAccountID,
            project: project,
            session: session,
            account: account,
            model: model,
            reasoning: reasoning,
            permissions: permissions,
            memory: memory,
            computerUsePolicy: computerUsePolicy,
            path: path,
            activity: .failed,
            instructions: instructions,
            transcript: [
                .init(text: String(localized: "! Wiederherstellung fehlgeschlagen", bundle: .main), tone: .warning),
                .init(text: failure.message, tone: .secondary),
            ],
            updatedAt: updatedAt,
            restoration: .failed(failure),
            handoffOrigin: handoffOrigin,
            provider: provider,
        )
    }
}
