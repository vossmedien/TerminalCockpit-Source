import Foundation

/// Legacy database payload retained only so existing workspaces round-trip without data loss.
/// It must not feed product UI, CLI arguments, plugin configuration, or authorization decisions.
public struct ComputerUseProjectAllowlist: Codable, Equatable, Hashable, Sendable {
    public static let empty = Self(applicationIdentifiers: [])

    public let applicationIdentifiers: [String]

    public init(applicationIdentifiers: [String]) {
        self.applicationIdentifiers = Array(Set(applicationIdentifiers.compactMap(Self.normalized))).sorted()
    }

    public func allows(_ applicationIdentifier: String) -> Bool {
        guard let identifier = Self.normalized(applicationIdentifier) else { return false }
        return applicationIdentifiers.contains(identifier)
    }

    public func adding(_ applicationIdentifier: String) -> Self {
        Self(applicationIdentifiers: applicationIdentifiers + [applicationIdentifier])
    }

    public func removing(_ applicationIdentifier: String) -> Self {
        guard let identifier = Self.normalized(applicationIdentifier) else { return self }
        return Self(applicationIdentifiers: applicationIdentifiers.filter { $0 != identifier })
    }

    public static func normalized(_ value: String) -> String? {
        let identifier = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !identifier.isEmpty, identifier.count <= 200,
              identifier.unicodeScalars.allSatisfy({ scalar in
                  CharacterSet.alphanumerics.contains(scalar) || ".-_".unicodeScalars.contains(scalar)
              })
        else { return nil }
        return identifier
    }
}
