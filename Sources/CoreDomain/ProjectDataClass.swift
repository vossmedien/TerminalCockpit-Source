import Foundation

/// What a project's data may reach (ADR 0057, D2). A project without an entry is `unknown` and stays
/// locked in the saving mode until the user classifies it or releases exactly that project.
public enum ProjectDataClass: String, Codable, CaseIterable, Equatable, Sendable {
    /// The user's own work without customer, private or secret data.
    case publicProject = "public"
    case customer
    case privateData = "private"
    case secret
    /// No entry recorded: locked by default.
    case unknown
}

/// A project's data class and the user's release for external providers in the saving mode. The
/// release is per project, revocable and carries its timestamp into the start receipt.
public struct ProjectDataClassification: Codable, Equatable, Sendable {
    public var dataClass: ProjectDataClass
    /// Set when the user released exactly this project; nil means locked.
    public var releasedAt: Date?
    /// Why the user released it; shown in the receipt.
    public var releaseReason: String?

    public init(dataClass: ProjectDataClass, releasedAt: Date? = nil, releaseReason: String? = nil) {
        self.dataClass = dataClass
        self.releasedAt = releasedAt
        self.releaseReason = releaseReason
    }

    public var isReleased: Bool {
        releasedAt != nil
    }

    /// Revoking keeps the class and drops only the release.
    public func revoked() -> Self {
        .init(dataClass: dataClass, releasedAt: nil, releaseReason: nil)
    }

    /// A release was given for one class only: changing the class drops it, so a release of an
    /// `unknown` project never carries over into `secret` (review W6). The same class keeps it.
    public func changingClass(to newClass: ProjectDataClass) -> Self {
        guard newClass != dataClass else { return self }
        return .init(dataClass: newClass, releasedAt: nil, releaseReason: nil)
    }
}

/// The default class when a project has no recorded entry. Customer projects keep the existing rule
/// (ADR 0039); MessingNo is private by the user's decision; everything else starts locked.
public enum ProjectDataClassRule {
    /// Projects the user named as private up front (D2).
    public static let privateProjectNames: Set<String> = ["messingno", "messing no"]

    public static func defaultClass(projectName: String, path: String, groupName: String?) -> ProjectDataClass {
        let name = projectName.lowercased().trimmingCharacters(in: .whitespaces)
        if privateProjectNames.contains(name) || path.lowercased().contains("/messingno") {
            return .privateData
        }
        if CustomerProjectRule.isCustomerByDefault(path: path, groupName: groupName) {
            return .customer
        }
        return .unknown
    }

    /// The recorded entry wins; otherwise the project's default class applies.
    public static func classification(
        projectName: String, path: String, groupName: String?, recorded: ProjectDataClassification?,
    ) -> ProjectDataClassification {
        recorded ?? .init(dataClass: defaultClass(projectName: projectName, path: path, groupName: groupName))
    }
}
