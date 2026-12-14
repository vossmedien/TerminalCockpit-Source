import CoreDomain
import Foundation
import InstructionFeature
import PersistenceAPI

struct WorkspaceRestoreBuildResult {
    let sessions: [WorkspaceSession]
    let rejectedReferenceCount: Int
}

enum WorkspaceRestoreBuilder {
    @MainActor
    static func build(
        workspace: PersistedWorkspace,
        accountNames: [AccountID: String],
        deepSeekAccountIDs: Set<AccountID> = [],
    ) async -> WorkspaceRestoreBuildResult {
        let restartProtectedSessionIDs = Set(CockpitRunningSessionMemory.load().map(SessionID.init(rawValue:)))
            .union(Set(CockpitRunningSessionMemory.goalsToResume().map(SessionID.init(rawValue:))))
        let uniqueAccounts = Set(workspace.sessions.map(\.accountID))
        let claudeAccountIDs = Set(uniqueAccounts.filter { ClaudeSessionSupport.isClaude($0) })
        return await Task.detached(priority: .userInitiated) {
            buildSynchronously(
                workspace: workspace,
                accountNames: accountNames,
                restartProtectedSessionIDs: restartProtectedSessionIDs,
                claudeAccountIDs: claudeAccountIDs,
                deepSeekAccountIDs: deepSeekAccountIDs,
                fileManager: .default,
            )
        }.value
    }

    static func buildSynchronously(
        workspace: PersistedWorkspace,
        accountNames: [AccountID: String],
        restartProtectedSessionIDs: Set<SessionID> = [],
        claudeAccountIDs: Set<AccountID> = [],
        deepSeekAccountIDs: Set<AccountID> = [],
        fileManager: FileManager,
    ) -> WorkspaceRestoreBuildResult {
        let projects = Dictionary(uniqueKeysWithValues: workspace.projects.map { ($0.id, $0) })
        let instructionSnapshots = Dictionary(uniqueKeysWithValues: workspace.projects.map {
            ($0.id, instructions($0))
        })
        let closedSessionIDs = Set(workspace.tiles.compactMap { tile in
            tile.visibility == .closed ? tile.sessionID : nil
        })
        var sessions: [WorkspaceSession] = []
        var representedThreads = Set<String>()
        var rejected = 0

        for reference in workspace.sessions
            .sorted(by: { ($0.lastActivityAt ?? $0.updatedAt) > ($1.lastActivityAt ?? $1.updatedAt) }) {
            guard let project = projects[reference.projectID] else {
                rejected += 1
                continue
            }
            if let threadID = reference.threadID, !representedThreads.insert(threadID).inserted {
                rejected += 1
                continue
            }
            sessions.append(session(
                reference: reference,
                project: project,
                accountName: CockpitAccountProjection.name(for: reference.accountID, in: accountNames),
                provider: resolvedProvider(
                    for: reference.accountID,
                    claudeAccountIDs: claudeAccountIDs,
                    deepSeekAccountIDs: deepSeekAccountIDs,
                ),
                fileManager: fileManager,
                defersClosedRecovery: closedSessionIDs.contains(reference.id)
                    && !restartProtectedSessionIDs.contains(reference.id),
                instructions: instructions(
                    project,
                    workingDirectory: reference.workingDirectory ?? project.canonicalPath,
                    rootSnapshot: instructionSnapshots[project.id] ?? .empty,
                ),
            ))
        }

        return WorkspaceRestoreBuildResult(sessions: sessions, rejectedReferenceCount: rejected)
    }
}

private extension WorkspaceRestoreBuilder {
    static func resolvedProvider(
        for accountID: AccountID,
        claudeAccountIDs: Set<AccountID>,
        deepSeekAccountIDs: Set<AccountID>,
    ) -> RuntimeProviderID {
        if OpenCodeSessionSupport.isOpenCodeAccount(accountID) {
            return .openCode
        }
        if AntigravitySessionSupport.isAntigravityAccount(accountID) {
            return .antigravity
        }
        if claudeAccountIDs.contains(accountID) {
            return .claude
        }
        if deepSeekAccountIDs.contains(accountID) {
            return .deepSeek
        }
        return WorkspaceSession.inferProvider(accountID: accountID)
    }

    static func session(
        reference: PersistedSessionReference,
        project: PersistedProject,
        accountName: String?,
        provider: RuntimeProviderID,
        fileManager: FileManager,
        defersClosedRecovery: Bool,
        instructions: InstructionSnapshot,
    ) -> WorkspaceSession {
        let workingDirectory = reference.workingDirectory ?? project.canonicalPath
        let failure = defersClosedRecovery ? nil : recoveryFailure(
            reference: reference,
            project: project,
            accountName: accountName,
            fileManager: fileManager,
        )
        return WorkspaceSession(
            id: reference.id,
            threadID: reference.threadID,
            projectID: project.id,
            accountID: reference.accountID,
            historyAccountID: reference.historyAccountID,
            project: project.name,
            session: reference.name,
            account: accountName ?? String(localized: "Account nicht verfügbar", bundle: .main),
            model: reference.model ?? "Standardmodell",
            reasoning: reference.reasoning ?? "Standard",
            permissions: reference.permissions,
            memory: reference.memory,
            computerUsePolicy: reference.computerUsePolicy,
            path: workingDirectory,
            activity: failure == nil ? .ready : .failed,
            instructions: instructions,
            transcript: recoveryTranscript(failure),
            updatedAt: reference.updatedAt,
            lastActivityAt: reference.lastActivityAt ?? reference.updatedAt,
            restoration: failure.map(WorkspaceSession.Restoration.failed) ?? .pending,
            handoffOrigin: reference.handoffOrigin,
            provider: provider,
        )
    }

    static func recoveryFailure(
        reference: PersistedSessionReference,
        project: PersistedProject,
        accountName: String?,
        fileManager: FileManager,
    ) -> WorkspaceRestorationFailure? {
        // A tile saved without a thread (a provider change on a closed tile) opens a fresh session;
        // only a present but unusable thread is a failure.
        guard reference.threadID == nil || validThread(reference.threadID, accountID: reference.accountID) else {
            return WorkspaceRestorationFailure(
                message: String(
                    localized: "Die gespeicherte Thread-ID fehlt oder ist ungültig. Wähle eine andere Session.",
                    bundle: .main,
                ),
                recovery: .none,
            )
        }
        guard accountName != nil else {
            return WorkspaceRestorationFailure(
                message: String(localized: "Das gespeicherte Accountprofil ist nicht verfügbar.", bundle: .main),
                recovery: .authenticate,
            )
        }
        guard directoryExists(project.canonicalPath, fileManager: fileManager) else {
            return WorkspaceRestorationFailure(
                message: String(
                    localized: "Der Projektordner ist nicht erreichbar. Repariere zuerst den Projektpfad.",
                    bundle: .main,
                ),
                recovery: .none,
            )
        }
        let workingDirectory = reference.workingDirectory ?? project.canonicalPath
        guard directoryExists(workingDirectory, fileManager: fileManager) else {
            return WorkspaceRestorationFailure(
                message: String(
                    localized: "Das gespeicherte Startverzeichnis ist nicht erreichbar. ",
                    bundle: .main,
                )
                    + String(
                        localized: "Wähle über „Startverzeichnis reparieren …“ einen vorhandenen Ordner.",
                        bundle: .main,
                    ),
                recovery: .repairWorkingDirectory,
                // The project folder was checked above: only the tile's own folder is gone.
                workingDirectoryRemoved: true,
            )
        }
        return nil
    }

    static func recoveryTranscript(_ failure: WorkspaceRestorationFailure?) -> [TerminalPreviewLine] {
        guard let failure else {
            return [
                .init(
                    text: String(localized: "› Bereit zur sicheren Wiederherstellung", bundle: .main),
                    tone: .secondary,
                ),
            ]
        }
        return [
            .init(text: String(localized: "! Wiederherstellung nicht gestartet", bundle: .main), tone: .warning),
            .init(text: failure.message, tone: .secondary),
        ]
    }

    static func instructions(_ project: PersistedProject) -> InstructionSnapshot {
        let root = URL(fileURLWithPath: expanded(project.canonicalPath), isDirectory: true)
        return InstructionSnapshotBuilder().make(projectRoot: root, workingDirectory: root)
    }

    static func instructions(
        _ project: PersistedProject,
        workingDirectory: String,
        rootSnapshot: InstructionSnapshot,
    ) -> InstructionSnapshot {
        let root = URL(fileURLWithPath: expanded(project.canonicalPath), isDirectory: true)
        let working = URL(fileURLWithPath: expanded(workingDirectory), isDirectory: true)
        guard root.standardizedFileURL != working.standardizedFileURL else { return rootSnapshot }
        return InstructionSnapshotBuilder().make(projectRoot: root, workingDirectory: working)
    }

    static func expanded(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }
}

extension WorkspaceRestoreBuilder {
    /// OpenCode 1.19.3 generates `ses_` plus 26 base62 characters (its native Identifier contract).
    /// Other providers retain their UUID check; a free profile never aliases a Codex home.
    static func validThread(
        _ thread: String?, accountID: AccountID, defaults: UserDefaults = .cockpit,
    ) -> Bool {
        guard let thread else { return false }
        guard OpenCodeSessionSupport.isOpenCodeAccount(accountID, defaults: defaults) else {
            return UUID(uuidString: thread) != nil
        }
        return thread.hasPrefix("ses_") && thread.utf8.count == 30
            && thread.dropFirst(4).utf8.allSatisfy {
                (48 ... 57).contains($0) || (65 ... 90).contains($0) || (97 ... 122).contains($0)
            }
    }

    /// Shared with the missing-folder takeover fallback; callers run it off the main thread.
    static func directoryExists(_ path: String, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: expanded(path), isDirectory: &isDirectory)
            && isDirectory.boolValue
    }
}
