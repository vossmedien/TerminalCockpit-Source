import Foundation

/// Chooses the ref every candidate starts from. An explicit `base` in `.cockpit/release.json` wins;
/// otherwise the repository's default branch counts: `refs/remotes/origin/HEAD`, else `origin/main` or
/// `origin/master`, whichever exists, with `origin/main` first so existing main repositories keep their base.
public enum ReleaseBaseBranch {
    public static let fallbacks = ["origin/main", "origin/master"]

    /// `refs/remotes/origin/master` → `origin/master`; nil for anything outside `refs/remotes/`.
    public static func remoteRef(symbolicRef output: String) -> String? {
        let prefix = "refs/remotes/"
        let ref = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ref.hasPrefix(prefix), ref.count > prefix.count else { return nil }
        return String(ref.dropFirst(prefix.count))
    }
}

extension ReleaseCandidateAssembler {
    /// The project's configuration with `base` resolved to the default branch unless the file sets it.
    func resolvedConfiguration() async throws -> ReleaseChannelConfiguration {
        var configuration = try ReleaseChannelConfiguration.load(projectRoot: store.projectRoot)
        if !configuration.baseIsExplicit {
            configuration.base = await defaultBase()
        }
        return configuration
    }

    /// Without any match it stays `origin/main`, whose resolution error names the missing ref as before.
    func defaultBase() async -> String {
        let root = store.projectRoot
        if let head = try? await git(["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"], in: root),
           head.status == 0, let ref = ReleaseBaseBranch.remoteRef(symbolicRef: Self.text(head.stdout)),
           await (try? revision(ref + "^{commit}", in: root)) != nil {
            return ref
        }
        for ref in ReleaseBaseBranch.fallbacks where await (try? revision(ref + "^{commit}", in: root)) != nil {
            return ref
        }
        return ReleaseBaseBranch.fallbacks[0]
    }
}
