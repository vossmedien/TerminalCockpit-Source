import Foundation

/// An execution profile that the Mac explicitly made available for a task-first launch.
/// The label is presentation-only; the UUID is the immutable selection carried back to the Mac.
public struct CompanionSessionAccount: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let provider: String

    public init(id: UUID, name: String, provider: String) {
        self.id = id
        self.name = name
        self.provider = provider
    }

    public var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && ["codex", "claude", "deepseek", "opencode", "antigravity"].contains(provider)
    }
}

/// A Mac-advertised, project-bound destination for one task-first session launch.
public struct CompanionSessionProject: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let path: String
    /// Empty on an older Mac; a phone then retains the legacy provider-only launch path.
    public let accounts: [CompanionSessionAccount]

    public init(id: UUID, name: String, path: String, accounts: [CompanionSessionAccount] = []) {
        self.id = id
        self.name = name
        self.path = path
        self.accounts = accounts
    }

    public var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && path.hasPrefix("/")
            && accounts.allSatisfy(\.isValid)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, path, accounts
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        path = try container.decode(String.self, forKey: .path)
        accounts = try container.decodeIfPresent([CompanionSessionAccount].self, forKey: .accounts) ?? []
    }
}
