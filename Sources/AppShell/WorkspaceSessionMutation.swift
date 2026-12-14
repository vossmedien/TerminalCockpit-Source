import Foundation
import PersistenceAPI

extension WorkspaceSession {
    func awaitingRestoration() -> WorkspaceSession {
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
            activity: activity,
            instructions: instructions,
            transcript: transcript,
            updatedAt: updatedAt,
            lastActivityAt: lastActivityAt,
            restoration: .pending,
            handoffOrigin: handoffOrigin,
            provider: provider,
        )
    }

    func withWorkingDirectory(_ path: String) -> WorkspaceSession {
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
            activity: activity,
            instructions: instructions,
            transcript: transcript,
            updatedAt: updatedAt,
            lastActivityAt: lastActivityAt,
            restoration: restoration,
            handoffOrigin: handoffOrigin,
            provider: provider,
        )
    }

    /// Same thread, account, goal and instructions in a replacement folder; the tile notes the change
    /// and a removed-folder failure becomes a pending restore.
    func continuing(inFallbackDirectory path: String, note: String) -> WorkspaceSession {
        let restoration: Restoration = if case .failed = restoration {
            threadID == nil ? .none : .pending
        } else {
            restoration
        }
        return WorkspaceSession(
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
            activity: activity,
            instructions: instructions,
            transcript: transcript + [.init(text: "› " + note, tone: .secondary)],
            updatedAt: updatedAt,
            lastActivityAt: lastActivityAt,
            restoration: restoration,
            handoffOrigin: handoffOrigin,
            provider: provider,
        )
    }

    func repairedWorkingDirectory(_ path: String) -> WorkspaceSession {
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
            activity: .ready,
            instructions: .empty,
            transcript: [
                .init(
                    text: String(
                        localized: "› Startverzeichnis repariert · bereit zur Wiederherstellung",
                        bundle: .main,
                    ),
                    tone: .secondary,
                ),
            ],
            updatedAt: Date(),
            restoration: threadID == nil ? .none : .pending,
            handoffOrigin: handoffOrigin,
            provider: provider,
        )
    }

    func retargeted(
        to project: PersistedProject,
        workingDirectory: String? = nil,
    ) -> WorkspaceSession {
        WorkspaceSession(
            id: id,
            threadID: nil,
            projectID: project.id,
            accountID: accountID,
            historyAccountID: historyAccountID,
            project: project.name,
            session: String(localized: "Neue Session", bundle: .main),
            account: account,
            model: model,
            reasoning: reasoning,
            permissions: project.defaultPermissions,
            memory: .disabled,
            computerUsePolicy: .off,
            path: workingDirectory ?? project.canonicalPath,
            activity: .ready,
            instructions: .empty,
            transcript: [],
            provider: provider,
        )
    }

    func materialized(
        threadID: String,
        name: String?,
        at date: Date = Date(),
    ) -> WorkspaceSession {
        WorkspaceSession(
            id: id,
            threadID: threadID,
            projectID: projectID,
            accountID: accountID,
            historyAccountID: historyAccountID,
            project: project,
            session: SessionDisplayName.suggestedTitle(for: self, nativeTitle: name) ?? session,
            account: account,
            model: model,
            reasoning: reasoning,
            permissions: permissions,
            memory: memory,
            computerUsePolicy: computerUsePolicy,
            path: path,
            activity: activity,
            instructions: instructions,
            transcript: transcript,
            updatedAt: date,
            lastActivityAt: date,
            restoration: restoration,
            handoffOrigin: handoffOrigin,
            provider: provider,
        )
    }

    func renamed(to name: String, at date: Date = Date()) -> WorkspaceSession {
        WorkspaceSession(
            id: id,
            threadID: threadID,
            projectID: projectID,
            accountID: accountID,
            historyAccountID: historyAccountID,
            project: project,
            session: name.trimmingCharacters(in: .whitespacesAndNewlines),
            account: account,
            model: model,
            reasoning: reasoning,
            permissions: permissions,
            memory: memory,
            computerUsePolicy: computerUsePolicy,
            path: path,
            activity: activity,
            instructions: instructions,
            transcript: transcript,
            updatedAt: date,
            lastActivityAt: lastActivityAt,
            restoration: restoration,
            handoffOrigin: handoffOrigin,
            provider: provider,
        )
    }

    /// Moves only the chat's native activity date, e.g. to the catalog's last activity after an
    /// import stamped the record with the import time. Identity and binding stay untouched.
    func withActivity(at date: Date) -> WorkspaceSession {
        WorkspaceSession(
            id: id, threadID: threadID, projectID: projectID, accountID: accountID,
            historyAccountID: historyAccountID, project: project, session: session, account: account,
            model: model, reasoning: reasoning, permissions: permissions, memory: memory,
            computerUsePolicy: computerUsePolicy, path: path, activity: activity, instructions: instructions,
            transcript: transcript, updatedAt: updatedAt, lastActivityAt: date,
            restoration: restoration, handoffOrigin: handoffOrigin, provider: provider,
        )
    }
}

extension WorkspaceSession {
    /// The retained process already owns this exact descriptor; only restoration state changes.
    func reattachedRetainedTerminal() -> WorkspaceSession {
        WorkspaceSession(
            id: id, threadID: threadID, projectID: projectID, accountID: accountID,
            historyAccountID: historyAccountID, project: project, session: session, account: account,
            model: model, reasoning: reasoning, permissions: permissions, memory: memory,
            computerUsePolicy: computerUsePolicy, path: path, activity: .starting,
            instructions: instructions, transcript: transcript, updatedAt: updatedAt,
            lastActivityAt: lastActivityAt, restoration: .none, handoffOrigin: handoffOrigin, provider: provider,
        )
    }
}
