import CoreDomain
import Foundation

/// Read-only evidence on an already running original backend. It grants no input or Goal authority.
public struct OrchestrationExistingLaunchProof: Sendable {
    public let accountID: AccountID
    public let sessionID: SessionID
    public let historyAccountID: AccountID
    public let threadID: String
    public let runtimeIdentifier: String
    public let processID: Int32
    public let processStartedAt: Date
    public let workingDirectory: String
    public let model: String?
    public let reasoningEffort: String?
    public let permissions: SessionPermissionConfiguration?
    public let originalConfigurationConfirmed: Bool
    public let capturedAt: Date
    private let validate: @Sendable () async throws -> Void

    public init(
        accountID: AccountID, sessionID: SessionID, historyAccountID: AccountID, threadID: String,
        runtimeIdentifier: String, processID: Int32, processStartedAt: Date, workingDirectory: String,
        model: String?, reasoningEffort: String?, permissions: SessionPermissionConfiguration?,
        originalConfigurationConfirmed: Bool, capturedAt: Date = Date(),
        validateBinding: @escaping @Sendable () async throws -> Void,
    ) {
        self.accountID = accountID; self.sessionID = sessionID; self.historyAccountID = historyAccountID
        self.threadID = threadID; self.runtimeIdentifier = runtimeIdentifier
        self.processID = processID; self.processStartedAt = processStartedAt; self.workingDirectory = workingDirectory
        self.model = model; self.reasoningEffort = reasoningEffort; self.permissions = permissions
        self.originalConfigurationConfirmed = originalConfigurationConfirmed; self.capturedAt = capturedAt
        validate = validateBinding
    }

    public func validateBinding() async throws {
        try await validate()
    }

    public func validating(_ check: @escaping @Sendable () async throws -> Void) -> Self {
        .init(
            accountID: accountID, sessionID: sessionID, historyAccountID: historyAccountID, threadID: threadID,
            runtimeIdentifier: runtimeIdentifier, processID: processID, processStartedAt: processStartedAt,
            workingDirectory: workingDirectory, model: model, reasoningEffort: reasoningEffort,
            permissions: permissions, originalConfigurationConfirmed: originalConfigurationConfirmed,
            capturedAt: capturedAt, validateBinding: {
                try await check(); try await validateBinding(); try await check()
            },
        )
    }

    /// Missing native settings cannot be filled from the requested launch configuration.
    public func unresolvedReason(for launch: NativeInstructionReceipt) -> String? {
        guard let plan = launch.launchPlan, sessionID == launch.target.sessionID,
              accountID == launch.target.accountID, historyAccountID == launch.target.accountID,
              launch.target.engineIdentifier == "codex", processID > 0, !runtimeIdentifier.isEmpty,
              !threadID.isEmpty, workingDirectory == plan.workingDirectory,
              launch.target.threadID.map({ $0 == threadID }) ?? true,
              launch.observedThreadID.map({ $0 == threadID }) ?? true else {
            return "LAUNCH_RUNTIME_BINDING_CHANGED"
        }
        guard model != nil, reasoningEffort != nil else { return "LAUNCH_MODEL_EVIDENCE_UNAVAILABLE" }
        guard model == plan.model, reasoningEffort == plan.reasoningEffort else { return "LAUNCH_MODEL_CHANGED" }
        guard let permissions else { return "LAUNCH_POLICY_EVIDENCE_UNAVAILABLE" }
        guard permissions == plan.permissions else { return "LAUNCH_POLICY_CHANGED" }
        guard originalConfigurationConfirmed else { return "LAUNCH_ORIGINAL_CONFIGURATION_UNPROVEN" }
        return nil
    }
}
