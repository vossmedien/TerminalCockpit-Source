import Foundation

/// What a free model's host does with prompts and code (ADR 0039). Recorded by hand from the
/// provider's own documentation; a model without a recorded policy is `unknown` and blocked.
public enum ModelDataPolicy: String, Codable, Sendable, CaseIterable {
    /// No retention and no training.
    case zeroRetention = "zero-retention"
    /// Prompts may improve the model.
    case training
    /// Prompts are retained or logged, without training.
    case logging
    /// Nothing recorded: never offered.
    case unknown
}

/// One free model a worker may run, as last seen in the public catalog.
public struct FreeModelCatalogEntry: Codable, Hashable, Sendable {
    /// The provider's own model ID, e.g. `glm-5.3-flash-free`.
    public let id: String
    /// The provider the CLI addresses it with, e.g. `opencode`.
    public let provider: String
    public let name: String
    public let contextWindow: Int
    public let reasoningEfforts: [String]
    public var dataPolicy: ModelDataPolicy
    public let firstSeen: Date
    public var lastSeen: Date

    public init(
        id: String, provider: String, name: String, contextWindow: Int, reasoningEfforts: [String],
        dataPolicy: ModelDataPolicy, firstSeen: Date, lastSeen: Date,
    ) {
        self.id = id
        self.provider = provider
        self.name = name
        self.contextWindow = contextWindow
        self.reasoningEfforts = reasoningEfforts
        self.dataPolicy = dataPolicy
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
    }

    /// The CLI's `provider/model` form.
    public var qualifiedID: String {
        provider + "/" + id
    }
}

/// Whether a project's code may reach free external models. Customer projects never do (user
/// decision 17.10.2026); projects in the `Websites-Shops` group or folder are customer projects
/// unless the user says otherwise, every other project is the user's own.
public enum CustomerProjectRule {
    public static let customerGroup = "Websites-Shops"

    public static func isCustomerByDefault(path: String, groupName: String?) -> Bool {
        groupName?.caseInsensitiveCompare(customerGroup) == .orderedSame
            || path.split(separator: "/").contains { $0.caseInsensitiveCompare(customerGroup) == .orderedSame }
    }

    /// The user's explicit choice wins over the default.
    public static func isCustomer(path: String, groupName: String?, override: Bool?) -> Bool {
        override ?? isCustomerByDefault(path: path, groupName: groupName)
    }
}

/// Which free models a worker may get: never a customer project, never a model whose data policy is
/// unknown (user decisions 17.10.2026), and only the worker classes the user enabled. Delegation
/// routing (D1) asks `preferred` for its free choice; it does not decide the class.
public enum FreeWorkerModelChoice {
    /// The classes allowed on principle (`mechanical`, `routine`, `demanding`). User decision 22.10.2026:
    /// the whole worker spectrum runs on free models; customer projects stay excluded.
    public static let workerClasses: Set<String> = ["mechanical", "routine", "demanding"]

    /// Which of `workerClasses` are switched on, as data. User decision 22.10.2026 switched the free route on
    /// for every worker class; user decision 26.10.2026 narrowed it to `mechanical`; user decision 12.11.2026
    /// (TC#73) replaces that for `routine`: OpenCode (Go model first, free models as the substitute) takes
    /// `mechanical` and `routine`, `demanding` stays on Claude. Customer projects stay excluded.
    public struct Enabled: Equatable, Sendable {
        public var classes: Set<String>

        public init(classes: Set<String>) {
            self.classes = classes.intersection(FreeWorkerModelChoice.workerClasses)
        }

        public static let current = Self(classes: ["mechanical", "routine"])
    }

    public static func eligible(
        _ catalog: [FreeModelCatalogEntry], taskClass: String, isCustomerProject: Bool, enabled: Enabled = .current,
    ) -> [FreeModelCatalogEntry] {
        guard !isCustomerProject, enabled.classes.contains(taskClass.lowercased()) else { return [] }
        return catalog.filter { $0.dataPolicy != .unknown }.sorted(by: ranks)
    }

    /// Zero retention first, then the larger context, then the stable ID order.
    public static func preferred(
        _ catalog: [FreeModelCatalogEntry], taskClass: String, isCustomerProject: Bool, enabled: Enabled = .current,
    ) -> FreeModelCatalogEntry? {
        eligible(catalog, taskClass: taskClass, isCustomerProject: isCustomerProject, enabled: enabled).first
    }

    /// Free models held back because their policy is not recorded yet, for the user's info note.
    public static func blocked(_ catalog: [FreeModelCatalogEntry]) -> [FreeModelCatalogEntry] {
        catalog.filter { $0.dataPolicy == .unknown }.sorted { $0.id < $1.id }
    }

    private static func ranks(_ lhs: FreeModelCatalogEntry, _ rhs: FreeModelCatalogEntry) -> Bool {
        let left = lhs.dataPolicy == .zeroRetention, right = rhs.dataPolicy == .zeroRetention
        if left != right {
            return left
        }
        if lhs.contextWindow != rhs.contextWindow {
            return lhs.contextWindow > rhs.contextWindow
        }
        return lhs.id < rhs.id
    }
}
