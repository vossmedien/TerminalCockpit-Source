import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// Checks a worker report's facts against Git when the report enters the handback ledger: every
/// commit it names must lie on the worker's branch, every changed file within the contract's
/// `owned_files`. Deviations become "prüfen" lines for the lead; nothing is blocked or rejected.
/// Ceiling: commits are recognised as 7–40 hex characters with at least one digit, so a hex-looking
/// word can be flagged and a SHA written with spaces is missed; the lead decides either way.
public enum ReportFactCheck {
    static let maxFindings = 8
    static let maxCandidates = 20

    /// Hex runs that may be commit IDs, without the IDs in `excluding` (delegation IDs and the like).
    public static func commitCandidates(in text: String, excluding: Set<String> = []) -> [String] {
        // `-` on either side excludes UUID segments and similar compound IDs.
        guard let expression = try? NSRegularExpression(pattern: #"(?<![0-9A-Za-z-])[0-9a-f]{7,40}(?![0-9A-Za-z-])"#)
        else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var seen = Set<String>()
        return expression.matches(in: text, range: range).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }.filter { candidate in
            candidate.contains(where: \.isNumber) && candidate.contains(where: \.isLetter)
                && !excluding.contains(candidate) && seen.insert(candidate).inserted
        }.prefix(maxCandidates).map(\.self)
    }

    /// A path is owned when it equals an entry, lies below a folder entry or matches a glob entry.
    /// `[` and `]` are literal (Next.js `[locale]` folders, TC#347); only `*` and `?` are wildcards.
    public static func isOwned(_ path: String, by owned: [String]) -> Bool {
        owned.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.contains { entry in
            let folder = entry.hasSuffix("/") ? entry : entry + "/"
            return path == entry || path.hasPrefix(folder) || fnmatch(literalBrackets(entry), path, 0) == 0
        }
    }

    /// The glob with every bracket escaped, so `fnmatch` reads it as the character itself.
    static func literalBrackets(_ glob: String) -> String {
        glob.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
    }

    /// The deterministic text of the result; empty means nothing to check. Commit IDs and file names
    /// come from the worker and its branch, so they stand in backticks as data.
    public static func findings(unknown: [String], offBranch: [String], foreign: [String]) -> [String] {
        let data = LeadStateDigest.inlineData
        let lines = unknown.map { "prüfen: Commit \(data($0)) existiert im Repository nicht" }
            + offBranch.map { "prüfen: Commit \(data($0)) liegt nicht auf dem Workerbranch" }
            + foreign.map { "prüfen: Datei \(data($0)) geändert, aber nicht in owned_files" }
        guard lines.count > maxFindings else { return lines }
        return Array(lines.prefix(maxFindings - 1)) + ["prüfen: … und \(lines.count - maxFindings + 1) weitere"]
    }

    /// `text`: what the worker claims (summary, path, next step or correction evidence).
    public static func check(
        text: String, ownedFiles: [String], worktree: URL, executor: any GitCommandExecuting,
        excluding: Set<String> = [],
    ) async -> [String] {
        let service = GitWorkspaceService(executor: executor)
        do {
            var unknown: [String] = []
            var offBranch: [String] = []
            for candidate in commitCandidates(in: text, excluding: excluding) {
                let resolved = try await service.command(
                    worktree, ["rev-parse", "--verify", "--quiet", "--end-of-options", candidate + "^{commit}"],
                )
                guard resolved.status == 0 else {
                    unknown.append(candidate)
                    continue
                }
                let onBranch = try await service.command(worktree, ["merge-base", "--is-ancestor", candidate, "HEAD"])
                if onBranch.status != 0 {
                    offBranch.append(candidate)
                }
            }
            let changed = try await changedFiles(worktree, service: service)
            let foreign = ownedFiles.isEmpty ? [] : changed.filter { !isOwned($0, by: ownedFiles) }
            return findings(unknown: unknown, offBranch: offBranch, foreign: foreign)
        } catch {
            return ["prüfen: Faktenprüfung nicht möglich (\(error.localizedDescription))"]
        }
    }

    /// Committed and uncommitted changes since the branch left the default branch, plus untracked files,
    /// relative to the repository root (as `owned_files` are). NUL-separated, so no path is quoted or split.
    /// `targets`: the refs to measure from, first match wins; nil uses the integration target.
    /// `revision`: pins the committed range to that commit; `worktree` then adds the checkout's own
    /// uncommitted and untracked files separately (false when HEAD no longer stands on `revision`).
    static func changedFiles(
        _ worktree: URL, service: GitWorkspaceService, targets: [String]? = nil, revision: String? = nil,
        includeWorktree: Bool = true,
    ) async throws -> [String] {
        let root = try await URL(fileURLWithPath: service.text(worktree, ["rev-parse", "--show-toplevel"]))
        let target = targets == nil ? try await GitParallelWork.integrationTarget(in: root, service: service) : nil
        guard let candidates = targets ?? target.map({ [$0.commit] }) else {
            throw GitExecutionError.failed(status: 1, detail: "Standardbranch nicht bestimmbar")
        }
        var base: String?
        for target in candidates where base == nil {
            let result = try await service.command(root, ["merge-base", revision ?? "HEAD", target])
            base = result.status == 0 ? try GitWorkspaceParsing.text(result.stdout) : nil
        }
        guard let base else {
            throw GitExecutionError.failed(status: 1, detail: "Merge-Base mit \(target?.name ?? "") fehlt")
        }
        var tracked = try await service.output(
            root, ["diff", "--name-only", "--no-renames", "-z", base] + (revision.map { [$0] } ?? []),
        )
        if revision != nil, includeWorktree {
            tracked += try await service.output(root, ["diff", "--name-only", "--no-renames", "-z", "HEAD"])
        }
        let untracked = !includeWorktree ? Data() : try await service.output(
            root,
            ["ls-files", "--others", "--exclude-standard", "--full-name", "-z"],
        )
        let files = (tracked + untracked).split(separator: 0).compactMap { String(bytes: $0, encoding: .utf8) }
        return Array(Set(files)).sorted()
    }
}
