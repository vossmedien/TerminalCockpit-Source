import Foundation

public enum GitIntegration {
    /// Begins a gap that says Git could not answer, rather than that the revision is not integrated.
    public static let failurePrefix = "Git-Prüfung fehlgeschlagen: "

    /// nil when integrated, otherwise why not; never changes the repository.
    public static func gap(
        revision: String, repository: URL, executor: any GitCommandExecuting,
    ) async -> String? {
        let service = GitWorkspaceService(executor: executor)
        do {
            guard let base = try await GitParallelWork.defaultBranch(in: repository, service: service) else {
                return "kein Default-Branch bestimmbar"
            }
            let local = try await isAncestor(revision, of: "refs/heads/" + base, repository, service: service)
            let remotes = try await service.text(repository, ["remote"]).split(separator: "\n")
            guard remotes.contains("origin") else {
                return local ? nil : "ungemergter Commit \(revision.prefix(8)) (nicht in \(base))"
            }
            let advertised = try await service.text(repository, ["ls-remote", "origin", "HEAD"])
            guard let tip = advertised.split(whereSeparator: \.isWhitespace).first.map(String.init),
                  GitWorkspaceParsing.objectID(tip) else { return "Projekt-Remote origin nicht lesbar" }
            if try await isAncestor(revision, of: tip, repository, service: service) {
                return nil
            }
            return local ? "Commit \(revision.prefix(8)) nur lokal; Push nach origin offen"
                : "ungemergter Commit \(revision.prefix(8)) (nicht in \(base))"
        } catch {
            return failurePrefix + error.localizedDescription
        }
    }

    /// A tip whose objects are not here yet is unconfirmed, not integrated.
    private static func isAncestor(
        _ revision: String, of target: String, _ repository: URL, service: GitWorkspaceService,
    ) async throws -> Bool {
        try await service.command(repository, ["merge-base", "--is-ancestor", revision, target]).status == 0
    }
}
