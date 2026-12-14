import Foundation

public enum MemoryPackScope: String, Codable, CaseIterable, Hashable, Sendable {
    case disabled
    case global
    case project

    public static func persisted(_ value: String?) -> Self {
        guard let value, let scope = Self(rawValue: value) else { return .disabled }
        return scope
    }
}

public struct MemoryPackConfiguration: Codable, Equatable, Hashable, Sendable {
    public static let disabled = Self(scope: .disabled)

    public let scope: MemoryPackScope
    public let approvedRootPath: String?
    public let ownerAccountID: AccountID?

    public init(
        scope: MemoryPackScope,
        approvedRootPath: String? = nil,
        ownerAccountID: AccountID? = nil,
    ) {
        let normalizedPath = Self.normalizedAbsolutePath(approvedRootPath)
        let hasRequiredOwner = scope != .global || ownerAccountID != nil
        guard scope != .disabled, let normalizedPath, hasRequiredOwner else {
            self.scope = .disabled
            self.approvedRootPath = nil
            self.ownerAccountID = nil
            return
        }
        self.scope = scope
        self.approvedRootPath = normalizedPath
        self.ownerAccountID = scope == .global ? ownerAccountID : nil
    }

    public static func persisted(
        scope: String?,
        approvedRootPath: String?,
        ownerAccountID: AccountID?,
    ) -> Self {
        Self(
            scope: MemoryPackScope.persisted(scope),
            approvedRootPath: approvedRootPath,
            ownerAccountID: ownerAccountID,
        )
    }

    public var isEnabled: Bool {
        scope != .disabled && approvedRootPath != nil
    }

    public func crossesAccountBoundary(sessionAccountID: AccountID) -> Bool {
        scope == .global && ownerAccountID.map { $0 != sessionAccountID } == true
    }
}

private extension MemoryPackConfiguration {
    static func normalizedAbsolutePath(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard (expanded as NSString).isAbsolutePath else { return nil }
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
    }
}
