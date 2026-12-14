import CodexAPI
import CoreDomain
import Foundation

public enum SessionHandoffTurnPolicy: String, CaseIterable, Codable, Hashable, Sendable {
    case waitForCompletion
    case interruptActiveTurn
}

public struct SessionHandoffOrigin: Equatable, Sendable {
    public let threadID: String
    public let account: CodexAccountDescriptor
    public let sessionName: String

    public init(threadID: String, account: CodexAccountDescriptor, sessionName: String) {
        self.threadID = threadID
        self.account = account
        self.sessionName = sessionName
    }
}

public struct SessionHandoffOutcome: Sendable {
    public let launch: CodexSessionLaunch
    public let origin: SessionHandoffOrigin
    public let transferredMessageCount: Int
    public let omittedMessageCount: Int

    public init(
        launch: CodexSessionLaunch,
        origin: SessionHandoffOrigin,
        transferredMessageCount: Int,
        omittedMessageCount: Int,
    ) {
        self.launch = launch
        self.origin = origin
        self.transferredMessageCount = transferredMessageCount
        self.omittedMessageCount = omittedMessageCount
    }
}

public enum SessionHandoffError: LocalizedError, Equatable, Sendable {
    case sourceChanged
    case sameAccount
    case waitTimedOut
    /// The handover failed; the new target could not be archived either. Both reasons are reported,
    /// because dropping the target is cleanup and must not speak for the handover.
    case rollbackFailed(targetThreadID: String, reason: String)
    case rolledBack(String)

    public var errorDescription: String? {
        switch self {
        case .sourceChanged: String(
                localized: "Der Quellverlauf hat sich geändert. Öffne die Kontextvorschau erneut.", bundle: .main,
            )
        case .sameAccount: String(localized: "Wähle für die Übergabe einen anderen Account.", bundle: .main)
        case .waitTimedOut: String(
                localized: "Der Quellturn arbeitet noch. Die Übergabe wurde nicht gestartet.",
                bundle: .main,
            )
        case let .rollbackFailed(threadID, reason):
            String(
                localized: "Die Übergabe scheiterte: \(reason) ",
                bundle: .main,
            )
                + String(
                    localized: "Der neue Zielthread \(threadID) konnte nicht archiviert werden. ",
                    bundle: .main,
                )
                + String(localized: "Die Quellsession blieb unverändert.", bundle: .main)
        case let .rolledBack(message):
            String(
                localized: "Die Übergabe wurde zurückgerollt; die Quellsession blieb unverändert. \(message)",
                bundle: .main,
            )
        }
    }
}

extension SessionCommandCoordinator {
    func completeHandoff(
        source: ProjectSessionReference,
        context: CodexHandoffContext,
        created: CodexCreatedSession,
        targetCommander: any CodexSessionCommanding,
        reasoningEffort: String?,
        permissions: SessionPermissionConfiguration,
        memory: MemoryPackConfiguration,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> SessionHandoffOutcome {
        let targetName = handoffName(source.title)
        do {
            let envelope = CodexHandoffEnvelope(
                sourceThreadID: source.threadID,
                sourceSessionName: source.title,
                sourceAccountName: source.account.name,
                context: context,
            )
            if let authorize {
                try await targetCommander.injectHandoff(
                    threadID: created.threadID, envelope: envelope, authorize: authorize,
                )
            } else {
                try await targetCommander.injectHandoff(threadID: created.threadID, envelope: envelope)
            }
            try await authorize?()
            try await targetCommander.renameSession(threadID: created.threadID, name: targetName)
            try await authorize?()
            return try await handoffOutcome(
                source: source,
                context: context,
                created: created,
                targetName: targetName,
                targetCommander: targetCommander,
                reasoningEffort: reasoningEffort,
                permissions: permissions,
                memory: memory,
            )
        } catch {
            let dropped = await targetCommander.dropPreparedTarget(created.threadID)
            guard dropped else {
                throw SessionHandoffError.rollbackFailed(
                    targetThreadID: created.threadID, reason: error.localizedDescription,
                )
            }
            throw SessionHandoffError.rolledBack(error.localizedDescription)
        }
    }

    func handoffOutcome(
        source: ProjectSessionReference,
        context: CodexHandoffContext,
        created: CodexCreatedSession,
        targetName: String,
        targetCommander: any CodexSessionCommanding,
        reasoningEffort: String?,
        permissions: SessionPermissionConfiguration,
        memory: MemoryPackConfiguration,
    ) async throws -> SessionHandoffOutcome {
        let named = CodexCreatedSession(
            threadID: created.threadID,
            name: targetName,
            workingDirectory: created.workingDirectory,
            model: created.model,
            instructionSources: created.instructionSources,
        )
        return try await SessionHandoffOutcome(
            launch: launch(
                created: named,
                fallbackTitle: targetName,
                reasoningEffort: reasoningEffort,
                permissions: permissions,
                memory: memory,
                commander: targetCommander,
            ),
            origin: SessionHandoffOrigin(
                threadID: source.threadID,
                account: source.account,
                sessionName: source.title,
            ),
            transferredMessageCount: context.visibleHistory.count,
            omittedMessageCount: context.omittedMessageCount,
        )
    }

    func handoffName(_ sourceName: String) -> String {
        let suffix = String(localized: " – Übergabe", bundle: .main)
        let maximumPrefix = max(1, 80 - suffix.count)
        return String(sourceName.prefix(maximumPrefix)) + suffix
    }
}
