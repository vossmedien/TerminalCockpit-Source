import Foundation

/// The only repositories the adapter may touch (plan §4.1, AC-14). Names are `owner/name`, compared
/// case-insensitively. CustomerA/CustomerB and customer repositories (`Websites-Shops/*`) are refused even when
/// someone lists them, and malformed names never reach a URL path.
public struct BoardRepositoryAllowlist: Equatable, Sendable {
    private let allowed: Set<String>

    public init(_ repositories: some Sequence<String>) {
        allowed = Set(repositories.map { $0.lowercased() }.filter { Self.isWellFormed($0) && !Self.isExcluded($0) })
    }

    /// The configured names, lowercased and sorted.
    public var repositories: [String] {
        allowed.sorted()
    }

    public func allows(_ repository: String) -> Bool {
        let name = repository.lowercased()
        return Self.isWellFormed(name) && !Self.isExcluded(name) && allowed.contains(name)
    }

    static func isWellFormed(_ name: String) -> Bool {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".."
                && part.unicodeScalars.allSatisfy { Self.nameScalars.contains($0) }
        }
    }

    static func isExcluded(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return lowered.hasPrefix("websites-shops/") || lowered.contains("customer-a") || lowered.contains("customer-b")
    }

    private static let nameScalars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-",
    )
}
