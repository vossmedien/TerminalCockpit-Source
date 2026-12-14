import Foundation

/// Adds the repository of a newly created project to `board.json` (TC#168). A trust boundary of its own in
/// front of the allowlist, which only judges names: only a github.com repository of the owner the listed
/// ones belong to, never a folder of a customer project and never an ASF/Sixt name.
public enum BoardRepositoryListing {
    /// Reason only: an `origin` URL can carry credentials and is never part of an error or a log.
    public enum Refusal: String, Equatable, Sendable {
        case notGitHub
        case foreignOwner
        case excludedName
        case customerFolder
        /// Was on the list before and is gone: whoever took it off decided that.
        case removedByHand
    }

    public enum Outcome: Equatable, Sendable {
        case listed(String)
        case alreadyListed(String)
        case refused(Refusal)
        /// `board.json` is missing, invalid, without an entry of its owner, or not writable; nothing changed, worth
        /// another try.
        case fileUnusable
    }

    private struct Listed: Decodable {
        var repositories: [String]
        var intakeRepository: String?
    }

    /// A folder under `Websites-Shops`, or one with an ASF/Sixt name on its path. Judged on the given and on
    /// the canonical path (symlinks and spelling resolved), for the folder and for the Git config it uses.
    public static func isCustomerFolder(_ path: String) -> Bool {
        let folder = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let places = [folder, folder.appending(path: ".git/config")].flatMap { place in
            let resolved = place.resolvingSymlinksInPath()
            let canonical = try? resolved.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath
            return [place, resolved] + (canonical.map { [URL(fileURLWithPath: $0)] } ?? [])
        }
        return places.contains { place in
            place.pathComponents.contains {
                $0.lowercased() == "websites-shops" || BoardRepositoryAllowlist.isExcluded($0)
            }
        }
    }

    /// `owner/name` of a github.com remote (https, ssh or scp form), lowercased; nil for any other host.
    static func repository(ofOrigin origin: String) -> String? {
        let text = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = #/(?:https|ssh)://(?:[^/\s?#\\]+@)?github\.com/(.+?)(?:\.git)?/?/#.ignoresCase()
        let scp = #/(?:[^/\s?#\\:@]+@)?github\.com:(.+?)(?:\.git)?/?/#.ignoresCase()
        guard let match = text.wholeMatch(of: url) ?? text.wholeMatch(of: scp) else { return nil }
        let name = match.1.lowercased()
        return BoardRepositoryAllowlist.isWellFormed(name) ? name : nil
    }

    /// The names a valid `board.json` lists now; empty for a missing or invalid file.
    public static func listed(in file: URL, isValid: (Data) -> Bool) -> Set<String> {
        guard let data = try? Data(contentsOf: file), isValid(data),
              let listed = try? JSONDecoder().decode(Listed.self, from: data) else { return [] }
        return Set(BoardRepositoryAllowlist(listed.repositories).repositories)
    }

    /// Whether this project may be listed at all, and under which name.
    static func admitted(
        origin: String, folder: String, projectName: String, owner: String,
    ) -> Result<String, RefusalError> {
        guard !isCustomerFolder(folder) else { return .failure(.init(reason: .customerFolder)) }
        guard let repository = repository(ofOrigin: origin) else { return .failure(.init(reason: .notGitHub)) }
        guard !BoardRepositoryAllowlist.isExcluded(repository), !BoardRepositoryAllowlist.isExcluded(projectName)
        else { return .failure(.init(reason: .excludedName)) }
        guard repository.hasPrefix(owner.lowercased() + "/") else { return .failure(.init(reason: .foreignOwner)) }
        return .success(repository)
    }

    struct RefusalError: Error {
        var reason: Refusal
    }

    /// Adds the project's repository at the end of the list. Unknown keys and the order of the entries stay,
    /// an entry in another case counts as present, one of `formerlyListed` that is gone stays off, and a file `isValid`
    /// refuses is left untouched. The write
    /// is atomic; call it off the main thread, one call at a time.
    public static func add(
        origin: String, folder: String, projectName: String, defaultIntake: String, formerlyListed: Set<String>,
        to file: URL, isValid: (Data) -> Bool,
    ) -> Outcome {
        let target = file.resolvingSymlinksInPath()
        guard let data = try? Data(contentsOf: target), isValid(data),
              let listed = try? JSONDecoder().decode(Listed.self, from: data),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return .fileUnusable }
        // The board's owner is the one of the intake repository, confirmed by a listed repository: a foreign
        // entry someone added by hand never widens what is listed automatically.
        let owner = (listed.intakeRepository ?? defaultIntake).split(separator: "/").first.map(String.init) ?? ""
        let allowlist = BoardRepositoryAllowlist(listed.repositories)
        guard !owner.isEmpty, allowlist.repositories.contains(where: { $0.hasPrefix(owner.lowercased() + "/") })
        else { return .fileUnusable }
        switch admitted(origin: origin, folder: folder, projectName: projectName, owner: owner) {
        case let .failure(refusal):
            return .refused(refusal.reason)
        case let .success(repository):
            guard !allowlist.allows(repository) else { return .alreadyListed(repository) }
            guard !formerlyListed.contains(repository) else { return .refused(.removedByHand) }
            object["repositories"] = listed.repositories + [repository]
            let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            guard let next = try? JSONSerialization.data(withJSONObject: object, options: options), isValid(next),
                  write(next, to: target) else { return .fileUnusable }
            return .listed(repository)
        }
    }

    /// Replaces the file in one step and keeps its permissions.
    private static func write(_ data: Data, to file: URL) -> Bool {
        let mode = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.posixPermissions]
        do {
            try data.write(to: file, options: .atomic)
        } catch {
            return false
        }
        if let mode {
            try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        }
        return true
    }
}
