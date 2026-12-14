import CoreDomain
import Foundation

public enum CodexVisibleMessageRole: String, Codable, Equatable, Sendable {
    case user
    case assistant
}

public struct CodexVisibleMessage: Codable, Equatable, Sendable {
    public let role: CodexVisibleMessageRole
    public let text: String
    /// Native item identity when available; not a timestamp or a text hash.
    public let id: String?

    public init(role: CodexVisibleMessageRole, text: String, id: String? = nil) {
        self.role = role
        self.text = text
        self.id = id
    }
}

public struct CodexHandoffLimits: Equatable, Sendable {
    public let maximumMessages: Int
    public let maximumCharacters: Int

    public init(maximumMessages: Int = 12, maximumCharacters: Int = 12000) {
        self.maximumMessages = max(1, maximumMessages)
        self.maximumCharacters = max(500, maximumCharacters)
    }
}

public struct CodexHandoffContext: Equatable, Sendable {
    public let visibleHistory: [CodexVisibleMessage]
    public let goal: String?
    public let lastPlan: String?
    public let omittedMessageCount: Int
    public let coverage: CodexHandoffCoverage?

    public init(
        visibleHistory: [CodexVisibleMessage],
        goal: String?,
        lastPlan: String?,
        omittedMessageCount: Int = 0,
        coverage: CodexHandoffCoverage? = nil,
    ) {
        self.visibleHistory = visibleHistory
        self.goal = goal
        self.lastPlan = lastPlan
        self.omittedMessageCount = omittedMessageCount
        self.coverage = coverage
    }

    /// Native goal metadata replaces the historical first-message fallback without clipping it.
    public func withGoal(_ goal: String?) -> Self {
        let measured = coverage.map {
            CodexHandoffCoverage(
                observedTurnCount: $0.observedTurnCount, hasEarlierTurns: $0.hasEarlierTurns,
                truncatedMessageCount: $0.truncatedMessageCount, goalWasTruncated: false,
                planWasTruncated: $0.planWasTruncated,
            )
        }
        return .init(
            visibleHistory: visibleHistory, goal: goal, lastPlan: lastPlan,
            omittedMessageCount: omittedMessageCount, coverage: measured,
        )
    }
}

public struct CodexHandoffEnvelope: Equatable, Sendable {
    public let sourceThreadID: String
    public let sourceSessionName: String
    public let sourceAccountName: String
    public let context: CodexHandoffContext
    /// Explicit target selection for provider migration; nil preserves native thread settings.
    public let model: String?
    public let reasoningEffort: String?
    /// The user's standing instruction for a target thread the handoff starts; an existing target
    /// keeps the instructions it started with.
    public let developerInstructions: String?
    /// Ephemeral native target overrides, never rendered into the handoff history.
    public let permissions: SessionPermissionConfiguration?
    public let configuration: Data?

    public init(
        sourceThreadID: String,
        sourceSessionName: String,
        sourceAccountName: String,
        context: CodexHandoffContext,
        model: String? = nil,
        reasoningEffort: String? = nil,
        developerInstructions: String? = nil,
        permissions: SessionPermissionConfiguration? = nil, configuration: Data? = nil,
    ) {
        self.sourceThreadID = sourceThreadID
        self.sourceSessionName = sourceSessionName
        self.sourceAccountName = sourceAccountName
        self.context = context
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.developerInstructions = developerInstructions
        self.permissions = permissions
        self.configuration = configuration
    }
}

public extension CodexSessionCommanding {
    func startSession(
        workingDirectory _: URL, model _: String?, developerInstructions _: String?,
        authorize _: @escaping @Sendable () async throws -> Void,
    ) async throws -> CodexCreatedSession {
        throw CodexThreadTransferError.unavailable
    }

    func injectHandoff(
        threadID _: String, envelope _: CodexHandoffEnvelope,
        authorize _: @escaping @Sendable () async throws -> Void,
    ) async throws {
        throw CodexThreadTransferError.unavailable
    }

    func prepareExternalHandoff(
        existingThreadID _: String?, workingDirectory _: URL, envelope _: CodexHandoffEnvelope,
        authorize _: @escaping @Sendable () async throws -> Void,
    ) async throws -> String {
        throw CodexThreadTransferError.unavailable
    }

    /// Implementations may use a short-lived native connection to release the target before its UI starts.
    func prepareExternalHandoff(
        existingThreadID: String?, workingDirectory: URL, envelope: CodexHandoffEnvelope,
    ) async throws -> String {
        guard envelope.permissions == nil, envelope.configuration == nil else {
            throw CodexInstructionSourceError.runtimeUnavailable
        }
        let threadID: String = if let existingThreadID {
            existingThreadID
        } else {
            try await startSession(
                workingDirectory: workingDirectory, model: envelope.model,
                developerInstructions: envelope.developerInstructions,
            ).threadID
        }
        do {
            try await injectHandoff(threadID: threadID, envelope: envelope)
        } catch {
            guard existingThreadID == nil else { throw error }
            let dropped = await dropPreparedTarget(threadID)
            throw CodexHandoffPreparationError.injectionFailed(
                reason: error.localizedDescription, leftoverThreadID: dropped ? nil : threadID,
            )
        }
        return threadID
    }

    /// Drops the target thread this preparation created. A provider that cannot archive a thread it
    /// started moments ago (no rollout yet, a writer that is still ending) is cleanup, never a
    /// second failure: the handover's own reason stays the result, and its message names the thread
    /// so the next start can retire it.
    func dropPreparedTarget(_ threadID: String) async -> Bool {
        await (try? archiveSession(threadID: threadID)) != nil
    }
}

public enum CodexHandoffPreparationError: LocalizedError, Sendable {
    /// The handover itself failed. `leftoverThreadID` names the target this call created only when
    /// the provider could not drop it again; a dropped target is gone and is not reported as left.
    case injectionFailed(reason: String, leftoverThreadID: String?)

    public var errorDescription: String? {
        switch self {
        case let .injectionFailed(reason, leftoverThreadID):
            let source = String(localized: "Die Quelle blieb unverändert.", bundle: .main)
            let cleanup = leftoverThreadID.map { threadID in
                String(
                    localized: "Der neue Zielthread \(threadID) blieb zurück; ",
                    bundle: .main,
                ) + source
            }
            return String(localized: "Die Kontextübernahme schlug fehl: \(reason) ", bundle: .main)
                + (cleanup ?? source)
        }
    }
}
