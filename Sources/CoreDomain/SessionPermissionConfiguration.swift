public enum CodexSandboxMode: String, Codable, CaseIterable, Hashable, Sendable {
    case readOnly = "read-only"
    case workspaceWrite = "workspace-write"
    case fullAccess = "danger-full-access"

    public static func persisted(_ value: String?) -> Self {
        guard let value, let mode = Self(rawValue: value) else { return .readOnly }
        return mode
    }
}

public enum CodexApprovalPolicy: String, Codable, CaseIterable, Hashable, Sendable {
    case untrusted
    case onRequest = "on-request"
    case never

    public static func persisted(_ value: String?) -> Self {
        guard let value, let policy = Self(rawValue: value) else { return .never }
        return policy
    }
}

public struct SessionPermissionConfiguration: Codable, Equatable, Sendable {
    public static let safeDefault = Self(sandboxMode: .workspaceWrite, approvalPolicy: .onRequest)
    public static let restrictiveFallback = Self(sandboxMode: .readOnly, approvalPolicy: .never)
    public static let fullAccessNoApproval = Self(sandboxMode: .fullAccess, approvalPolicy: .never)

    public let sandboxMode: CodexSandboxMode
    public let approvalPolicy: CodexApprovalPolicy

    public init(sandboxMode: CodexSandboxMode, approvalPolicy: CodexApprovalPolicy) {
        self.sandboxMode = sandboxMode
        self.approvalPolicy = approvalPolicy
    }

    public var commandLineArguments: [String] {
        ["--sandbox", sandboxMode.rawValue, "--ask-for-approval", approvalPolicy.rawValue]
    }

    public var requiresExplicitConsent: Bool {
        sandboxMode == .fullAccess
    }

    public func canApply(explicitlyAcknowledged: Bool) -> Bool {
        !requiresExplicitConsent || explicitlyAcknowledged
    }
}
