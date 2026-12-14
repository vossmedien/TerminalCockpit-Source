import Foundation

/// Repository identity across renames (#31): the allowlist names repositories, GitHub's `databaseId`
/// keeps them. Learned from the listing while a name still matches, and resolved once per connection
/// through GitHub's rename redirect for a configured name that no longer appears in the listing.
public extension GitHubBoardAdapter {
    /// Every name the repository had, current first, so a folder whose `origin` still names the old
    /// repository is found after a rename. Just the given name for a repository the board never saw.
    func knownNames(of repository: String) -> [String] {
        repositories.knownNames(of: repository)
    }

    internal func allowsRepository(_ name: String, id: Int? = nil) -> Bool {
        repositories.allows(name, id: id, allowlist: configuration.allowlist)
    }

    /// Learns ids from one listing, then resolves configured names absent from it (renamed while the
    /// cockpit did not run). Each configured name is asked at most once per connection.
    internal func learnRepositories(from entries: [GitHubBoardGraphQL.ItemsPayload.Entry]) async {
        var present = Set<String>()
        for entry in entries {
            guard let repository = entry.content?.repository else { continue }
            present.insert(repository.nameWithOwner.lowercased())
            if let id = repository.databaseId {
                repositories.observe(id: id, name: repository.nameWithOwner, allowlist: configuration.allowlist)
            }
        }
        for name in configuration.allowlist.repositories
            where !present.contains(name) && !repositories.knows(name) && !repositories.attempted.contains(name) {
            repositories.attempted.insert(name)
            guard let resolved = try? await resolveRepository(name) else { continue }
            repositories.adopt(
                id: resolved.id, configured: name, current: resolved.fullName, allowlist: configuration.allowlist,
            )
        }
    }

    /// The repository's current name for a write: GitHub redirects only reads of a renamed repository.
    internal func currentName(of repository: String) async -> String {
        let lowered = repository.lowercased()
        if !repositories.knows(lowered), configuration.allowlist.allows(lowered),
           !repositories.attempted.contains(lowered) {
            repositories.attempted.insert(lowered)
            if let resolved = try? await resolveRepository(lowered) {
                repositories.adopt(
                    id: resolved.id, configured: lowered, current: resolved.fullName,
                    allowlist: configuration.allowlist,
                )
            }
        }
        return repositories.knownNames(of: lowered).first ?? lowered
    }

    /// `GET /repos/{name}`; GitHub answers an old name with a redirect to the renamed repository.
    private func resolveRepository(_ name: String) async throws -> ResolvedRepository {
        let response = try await send(method: "GET", path: "/repos/\(name)", reference: nil)
        return try JSONDecoder().decode(ResolvedRepository.self, from: response.body)
    }

    internal struct ResolvedRepository: Decodable {
        var id: Int
        var fullName: String

        enum CodingKeys: String, CodingKey {
            case id
            case fullName = "full_name"
        }
    }

    /// The API path of a redirect target; nil for any other host, so the token never leaves the API.
    internal static func redirectPath(_ location: String?) -> String? {
        guard let location else { return nil }
        if location.hasPrefix("/"), !location.hasPrefix("//") {
            return location
        }
        guard let url = URL(string: location), url.scheme == "https", url.host == "api.github.com",
              url.user == nil, url.port == nil else { return nil }
        let query = url.query.map { "?\($0)" } ?? ""
        return url.path + query
    }
}
