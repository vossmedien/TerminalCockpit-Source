import Foundation
import ProjectFeature

/// TC#400: the Cockpit's own proof that a commit is already integrated: it is an ancestor of the repository's
/// integration target (`GitParallelWork.integrationTarget`, origin/<default> when it includes the local one).
/// Only Git read commands run; the lead's text never counts as the proof. Used where a lead closes work whose
/// content landed on the default branch another way: `accepted` after `changesRequested` on the same revision,
/// and the `superseded` end of `cockpit_delegate_cancel`.
public enum IntegratedRevision {
    public struct Check: Equatable, Sendable {
        /// "origin/main@<12 hex>" when proven; nil otherwise.
        public let proof: String?
        /// Why it is not proven; nil when it is.
        public let refusal: String?

        public static func proven(_ proof: String) -> Check {
            .init(proof: proof, refusal: nil)
        }

        public static func refused(_ why: String) -> Check {
            .init(proof: nil, refusal: why)
        }
    }

    /// A 7–40 hex commit name, nothing a shell or Git would read as an option.
    public static func isCommitName(_ value: String) -> Bool {
        (7 ... 40).contains(value.count) && value.allSatisfy(\.isHexDigit)
    }

    /// The first repository of `repositories` (existing directories only) that knows `commit` decides.
    public static func check(
        _ commit: String, in repositories: [URL], executor: any GitCommandExecuting,
    ) async -> Check {
        guard isCommitName(commit) else { return .refused("kein Commit-Name (7–40 Hex-Zeichen)") }
        let service = GitWorkspaceService(executor: executor)
        var refusal = "kein Repository erreichbar"
        for repository in repositories where FileManager.default.fileExists(atPath: repository.path) {
            do {
                let known = try await service.command(
                    repository, ["rev-parse", "--verify", "--quiet", "--end-of-options", commit + "^{commit}"],
                )
                guard known.status == 0 else {
                    refusal = "Commit \(commit.prefix(12)) im Repository unbekannt"
                    continue
                }
                guard let target = try await GitParallelWork.integrationTarget(in: repository, service: service)
                else { return .refused("Standardbranch nicht bestimmbar") }
                let ancestor = try await service.command(
                    repository, ["merge-base", "--is-ancestor", commit, target.commit],
                )
                switch ancestor.status {
                case 0: return .proven("\(target.name)@\(target.commit.prefix(12))")
                case 1: return .refused("Commit \(commit.prefix(12)) ist kein Vorfahre von \(target.name)")
                default: refusal = "Git-Prüfung fehlgeschlagen (Exit \(ancestor.status))"
                }
            } catch {
                refusal = "Git-Prüfung fehlgeschlagen"
            }
        }
        return .refused(refusal)
    }
}
