import Foundation

/// One model as the target account's catalog confirms it. The policy reads no provider names, only
/// the confirmed capabilities and the recorded data policy (ADR 0025, 0039).
public struct SpendingModel: Equatable, Sendable {
    public let provider: String
    public let id: String
    public let efforts: [String]
    /// The policy recorded for this model, if any; nil means only the profile's own record counts.
    public let dataPolicy: ModelDataPolicy?
    public let isFree: Bool
    /// True for a model on the user's own Claude/Codex subscription or API account. There is no
    /// third-party policy record for those; the existing customer-project rule and the project's data
    /// class bound them, exactly as before the saving mode (review 7, W4). Without this flag every
    /// Haiku/Sonnet profile and every escalation failed with "policy unknown" because the production
    /// catalog answers `dataPolicy: nil` for own accounts.
    public let isOwnProvider: Bool

    public init(
        provider: String, id: String, efforts: [String], dataPolicy: ModelDataPolicy? = nil, isFree: Bool = false,
        isOwnProvider: Bool = false,
    ) {
        self.provider = provider
        self.id = id
        self.efforts = efforts
        self.dataPolicy = dataPolicy
        self.isFree = isFree
        self.isOwnProvider = isOwnProvider
    }
}

/// What a start is for. The cost rule applies to delegated workers only: a bound project lead and the
/// orchestrator itself are never routed by the worker profile (ADR 0039); their project data and the
/// target's confirmed policy still decide, exactly as for a worker (review 7, blocker 2).
public enum SpendingSubject: Equatable, Sendable {
    case worker
    case lead
    case orchestrator

    public var isWorker: Bool {
        self == .worker
    }
}

/// Everything the saving-mode decision needs, resolved by the caller. No I/O happens here; the gate
/// in `Sources/AppShell` fills the fields from settings, project and catalog.
public struct SpendingRequest: Equatable, Sendable {
    public var taskClass: DelegationTaskClass?
    /// The resolved provider, after table, register, free route and fallback had their say.
    public var provider: String?
    public var model: String?
    public var effort: String?
    public var accountID: AccountID?
    public var isSubscriptionAccount: Bool
    public var dataClass: ProjectDataClass
    public var dataReleasedAt: Date?
    /// The target account's models, or empty when no catalog could confirm anything.
    public var catalog: [SpendingModel]
    public var delegationID: String?
    /// The project the delegation belongs to; a one-off approval is bound to it (D4).
    public var projectID: String?
    /// Worker by default; a lead or the orchestrator itself carries its own role.
    public var subject: SpendingSubject

    public init(
        taskClass: DelegationTaskClass? = nil, provider: String? = nil, model: String? = nil, effort: String? = nil,
        accountID: AccountID? = nil, isSubscriptionAccount: Bool = true,
        dataClass: ProjectDataClass = .unknown, dataReleasedAt: Date? = nil,
        catalog: [SpendingModel] = [], delegationID: String? = nil, projectID: String? = nil,
        subject: SpendingSubject = .worker,
    ) {
        self.taskClass = taskClass
        self.provider = provider
        self.model = model
        self.effort = effort
        self.accountID = accountID
        self.isSubscriptionAccount = isSubscriptionAccount
        self.dataClass = dataClass
        self.dataReleasedAt = dataReleasedAt
        self.catalog = catalog
        self.delegationID = delegationID
        self.projectID = projectID
        self.subject = subject
    }
}
