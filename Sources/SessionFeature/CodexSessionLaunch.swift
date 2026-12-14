import CodexAPI
import CoreDomain
import Foundation
import InstructionFeature
import MemoryFeature

public struct CodexSessionMaterialization: Equatable, Sendable {
    public let baselineThreadIDs: Set<String>
    public let startedAt: Date

    public init(baselineThreadIDs: Set<String>, startedAt: Date) {
        self.baselineThreadIDs = baselineThreadIDs
        self.startedAt = startedAt
    }
}

public struct CodexSessionLaunch: Sendable {
    public let threadID: String?
    public let account: CodexAccountDescriptor
    public let title: String
    public let model: String?
    public let reasoningEffort: String?
    public let permissions: SessionPermissionConfiguration
    public let memory: MemoryPackConfiguration
    public let instructions: InstructionSnapshot
    public let workingDirectory: URL
    public let plan: CodexLaunchPlan
    public let materialization: CodexSessionMaterialization?
    public let nativeCoordinationStartup: CodexNativeCoordinationStartup?
    /// The native thread's last activity, when reopening an existing conversation. nil starts now.
    public let lastActivityAt: Date?

    public init(
        threadID: String?,
        account: CodexAccountDescriptor,
        title: String,
        model: String?,
        reasoningEffort: String? = nil,
        permissions: SessionPermissionConfiguration = .safeDefault,
        memory: MemoryPackConfiguration = .disabled,
        instructions: InstructionSnapshot = .empty,
        workingDirectory: URL,
        plan: CodexLaunchPlan,
        materialization: CodexSessionMaterialization? = nil,
        nativeCoordinationStartup: CodexNativeCoordinationStartup? = nil,
        lastActivityAt: Date? = nil,
    ) {
        self.threadID = threadID
        self.account = account
        self.title = title
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.permissions = permissions
        self.memory = memory
        self.instructions = instructions
        self.workingDirectory = workingDirectory
        self.plan = plan
        self.materialization = materialization
        self.nativeCoordinationStartup = nativeCoordinationStartup
        self.lastActivityAt = lastActivityAt
    }

    /// The same native launch with the reopened thread's last activity; managed restores know it
    /// only after building the remote connection.
    public func withLastActivityAt(_ date: Date?) -> Self {
        Self(
            threadID: threadID, account: account, title: title, model: model,
            reasoningEffort: reasoningEffort, permissions: permissions, memory: memory,
            instructions: instructions, workingDirectory: workingDirectory, plan: plan,
            materialization: materialization, nativeCoordinationStartup: nativeCoordinationStartup,
            lastActivityAt: date,
        )
    }
}
