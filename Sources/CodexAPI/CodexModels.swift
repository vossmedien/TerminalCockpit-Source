import CoreDomain
import Foundation

public struct CodexReasoningOption: Codable, Equatable, Sendable {
    public let effort: String
    public let description: String

    public init(effort: String, description: String) {
        self.effort = effort
        self.description = description
    }
}

public struct CodexModelUpgrade: Codable, Equatable, Sendable {
    public let model: String
    public let copy: String?
    public let migrationMarkdown: String?
    public let link: String?

    public init(model: String, copy: String?, migrationMarkdown: String?, link: String?) {
        self.model = model
        self.copy = copy
        self.migrationMarkdown = migrationMarkdown
        self.link = link
    }
}

public struct CodexModelOption: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let model: String
    public let displayName: String
    public let description: String
    public let hidden: Bool
    public let isDefault: Bool
    public let defaultReasoningEffort: String
    public let reasoningOptions: [CodexReasoningOption]
    public let availabilityMessage: String?
    public let upgrade: CodexModelUpgrade?

    public init(
        id: String,
        model: String,
        displayName: String,
        description: String,
        hidden: Bool,
        isDefault: Bool,
        defaultReasoningEffort: String,
        reasoningOptions: [CodexReasoningOption],
        availabilityMessage: String? = nil,
        upgrade: CodexModelUpgrade? = nil,
    ) {
        self.id = id
        self.model = model
        self.displayName = displayName
        self.description = description
        self.hidden = hidden
        self.isDefault = isDefault
        self.defaultReasoningEffort = defaultReasoningEffort
        self.reasoningOptions = reasoningOptions
        self.availabilityMessage = availabilityMessage
        self.upgrade = upgrade
    }
}

public protocol CodexModelCatalogReading: Sendable {
    var account: CodexAccountDescriptor { get }
    func readModels(includeHidden: Bool) async throws -> [CodexModelOption]
}
