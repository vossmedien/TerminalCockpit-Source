import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// The Git-only checks behind `IntegrationPrecheck`.
extension IntegrationPrecheck {
    typealias Target = (name: String, ref: String, commit: String)
    static func mergeTarget(root: URL, service: GitWorkspaceService) async throws -> Target? {
        try await GitParallelWork.integrationTarget(in: root, service: service)
    }

    /// `worktree`: whether the checkout still stands on `revision`, so its uncommitted changes matter;
    /// nil skips the checkout context (a refresh against a moved target).
    /// Attributes come from the target commit: a worker's own `.gitattributes` (e.g. `merge=union`)
    /// must not hide a conflict the real merge into the target would show.
    static func mergeCheck(
        root: URL, revision: String, target: Target?, worktree: Bool?, _ service: GitWorkspaceService,
    ) async throws -> Check {
        guard let target else { return Check(.check, "Merge prüfen", ["prüfen: Standardbranch nicht bestimmbar"]) }
        let ahead = try await service.text(root, ["rev-list", "--count", "\(target.commit)..\(revision)"])
        let behind = try await service.text(root, ["rev-list", "--count", "\(revision)..\(target.commit)"])
        let distance = "\(ahead) voraus, \(behind) hinter \(target.name)"
        let result = try await service.command(root, [
            "--attr-source=\(target.commit)", "merge-tree", "--write-tree", "--name-only", "--no-messages", "-z",
            target.commit, revision,
        ], changesRepository: true)
        var context: [String] = []
        if let worktree {
            context = try await worktreeContext(root: root, revision: revision, current: worktree, service)
        }
        switch result.status {
        case 0:
            return Check(context.isEmpty ? .passed : .check, "Merge ok (\(distance))", context)
        case 1:
            let conflicts = try GitWorkspaceParsing.paths(result.stdout).dropFirst()
            let paths = conflicts.prefix(4).map(LeadStateDigest.inlineData).joined(separator: ", ")
            let more = conflicts.count > 4 ? " …" : ""
            return Check(.failed, "Merge-Konflikt (\(distance))", [
                "Fehler: Konflikt mit \(target.name) in \(conflicts.count) Datei(en): \(paths)\(more)",
            ] + context)
        default:
            return Check(
                .check,
                "Merge prüfen (\(distance))",
                ["prüfen: merge-tree endete mit Status \(result.status)"],
            )
        }
    }

    static func worktreeContext(
        root: URL, revision: String, current: Bool, _ service: GitWorkspaceService,
    ) async throws -> [String] {
        guard current else {
            return ["prüfen: Branch-HEAD hat sich bewegt; geprüft ist die erfasste Revision \(revision.prefix(10))"]
        }
        let dirty = try await GitWorkspaceParsing.statusPaths(
            service.output(root, ["status", "--porcelain=v1", "-z", "--untracked-files=all"]),
        )
        return dirty.isEmpty ? [] : [
            "prüfen: \(dirty.count) nicht committete Änderung(en); Merge und Testbeleg gelten nur für den Commit",
        ]
    }

    /// `content`: findings of `contentFindings`, appended as "prüfen" lines.
    static func diffCheck(changed: [String], ownedFiles: [String], content: [String] = []) -> Check {
        guard !changed.isEmpty else { return Check(.check, "Diff prüfen", ["prüfen: keine Änderung im Branch"]) }
        guard !ownedFiles.isEmpty
        else { return Check(.check, "Diff prüfen", ["prüfen: owned_files fehlen im Vertrag"] + content) }
        let foreign = changed.filter { !ReportFactCheck.isOwned($0, by: ownedFiles) }
        let protected = changed.filter { !ownedFiles.contains($0) && isProtected($0) }
        var lines = protected.prefix(4).map { "prüfen: geschützter Pfad \(LeadStateDigest.inlineData($0)) geändert" }
        if !foreign.isEmpty {
            lines.insert("prüfen: \(foreign.count) Datei(en) außerhalb owned_files (Faktenprüfung)", at: 0)
        }
        lines += content
        return Check(lines.isEmpty ? .passed : .check, lines.isEmpty ? "Diff ok" : "Diff prüfen", lines)
    }

    /// Content of the committed change that a weaker worker leaves behind: added lines that are only a
    /// placeholder, and files that shrank by at least `shrinkLimit`. Hints for the lead, never a block.
    /// Ceiling: a line heuristic and byte sizes; a placeholder inside real code or a deliberate large
    /// deletion reads the same. Files below `shrinkMinimumBytes` are left out as too small to judge.
    static func contentFindings(
        added: [String: [String]], sizes: [String: (old: Int, new: Int)],
    ) -> [String] {
        let data = LeadStateDigest.inlineData
        let placeholders = added.keys.sorted().compactMap { path -> String? in
            let count = added[path, default: []].count { isPlaceholder($0, path: path) }
            return count == 0 ? nil : "prüfen: \(count) Platzhalterzeile(n) in \(data(path))"
        }
        let shrunk = sizes.keys.sorted().compactMap { path -> String? in
            guard let size = sizes[path], size.old >= shrinkMinimumBytes,
                  Double(size.old - size.new) >= Double(size.old) * shrinkLimit else { return nil }
            let percent = Int((Double(size.old - size.new) / Double(size.old) * 100).rounded(.down))
            return "prüfen: \(data(path)) um \(percent) % geschrumpft (\(size.old) → \(size.new) Bytes)"
        }
        return Array((placeholders + shrunk).prefix(4))
    }

    /// A promised interface whose name (the text before ":") occurs in no added line of the change.
    /// Ceiling: a literal substring match over the added lines of at most `contentPathLimit` files and at
    /// most `maxInterfaceFindings` hints; a name that exists but changed meaning, or one only renamed in
    /// untouched code, reads the same. Upgrade path: a symbol-aware check per language.
    static func interfaceFindings(provides: [String], added: [String: [String]]) -> [String] {
        let text = added.values.joined().joined(separator: "\n")
        let missing = provides.map(DelegationContract.interfaceName).filter { !$0.isEmpty && !text.contains($0) }
        return missing.prefix(maxInterfaceFindings).map {
            "prüfen: Schnittstelle \(LeadStateDigest.inlineData($0)) nicht im Diff gefunden"
        }
    }

    static let maxInterfaceFindings = 4
    /// 80 %: a rewrite rarely loses that much of a file; a truncated one does (Atomic Agent's replace guard).
    static let shrinkLimit = 0.8
    static let shrinkMinimumBytes = 400
    /// A line that stands for omitted code: only an ellipsis (not in Python stubs or YAML, where `...` is
    /// syntax), or a comment saying the rest is unchanged.
    static func isPlaceholder(_ line: String, path: String) -> Bool {
        let start = line.trimmingCharacters(in: .whitespaces)
        let text = start.trimmingCharacters(in: CharacterSet(charactersIn: "/#*-<>!{}[]() ")).lowercased()
        let ellipsisIsSyntax = ["py", "pyi", "yml", "yaml"].contains((path as NSString).pathExtension.lowercased())
        let ellipsis = text == "…" || text.count > 1 && text.allSatisfy { $0 == "." || $0 == "…" }
        if !ellipsisIsSyntax, ellipsis {
            return true
        }
        let commented = ["//", "#", "/*", "<!--", "--"].contains { start.hasPrefix($0) }
        return commented && placeholderPhrases.contains { text.contains($0) }
    }

    static let placeholderPhrases = [
        "rest of the code", "rest of the file", "rest of file", "existing code here", "existing code ...",
        "existing code …", "rest unverändert", "restlicher code", "übriger code",
    ]
    /// Added lines per file and old/new byte sizes of the files the revision added or modified since
    /// `base`, at most `contentPathLimit` of them, so the Git output stays small in large repositories.
    static func content(
        root: URL, base: String, revision: String, _ service: GitWorkspaceService,
    ) async throws -> (added: [String: [String]], sizes: [String: (old: Int, new: Int)]) {
        let names = try await service.output(root, [
            "diff", "--name-only", "-z", "--no-renames", "--diff-filter=AM", base, revision,
        ])
        let paths = names.split(separator: 0).prefix(contentPathLimit).compactMap { String(bytes: $0, encoding: .utf8) }
        guard !paths.isEmpty else { return ([:], [:]) }
        let patch = try await service.text(root, [
            "-c", "core.quotePath=false", "--literal-pathspecs", "diff", "-U0", "--no-color", "--no-ext-diff",
            "--no-renames",
            base, revision,
            "--",
        ] + paths)
        let old = try await blobSizes(root: root, commit: base, paths: paths, service)
        let new = try await blobSizes(root: root, commit: revision, paths: paths, service)
        var sizes: [String: (old: Int, new: Int)] = [:]
        for (path, size) in new {
            if let before = old[path], before != size {
                sizes[path] = (before, size)
            }
        }
        return (addedLines(patch), sizes)
    }

    static let contentPathLimit = 200
    /// `+` lines per file of a `-U0` patch; a file header counts only before the file's first hunk.
    static func addedLines(_ patch: String) -> [String: [String]] {
        var added: [String: [String]] = [:]
        var file: String?
        var header = false
        for line in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") {
                header = true
                file = nil
            } else if header, line.hasPrefix("+++ ") {
                // Git ends a header path with a TAB when it contains a space.
                file = line.hasPrefix("+++ b/") ? String(line.dropFirst(6)).trimmingCharacters(in: ["\t"]) : nil
            } else if line.hasPrefix("@@") {
                header = false
            } else if !header, let file, line.hasPrefix("+") {
                added[file, default: []].append(String(line.dropFirst()))
            }
        }
        return added
    }

    private static func blobSizes(
        root: URL, commit: String, paths: [String], _ service: GitWorkspaceService,
    ) async throws -> [String: Int] {
        let listing = try await service.output(
            root,
            ["--literal-pathspecs", "ls-tree", "-l", "-z", commit, "--"] + paths,
        )
        var sizes: [String: Int] = [:]
        for entry in listing.split(separator: 0) {
            guard let text = String(bytes: entry, encoding: .utf8), let tab = text.firstIndex(of: "\t")
            else { continue }
            let fields = text[..<tab].split(separator: " ", omittingEmptySubsequences: true)
            if fields.count == 4, fields[1] == "blob", let size = Int(fields[3]) {
                sizes[String(text[text.index(after: tab)...])] = size
            }
        }
        return sizes
    }

    static func isProtected(_ path: String) -> Bool {
        protectedPaths.contains { path == $0 || $0.hasSuffix("/") && path.hasPrefix($0) }
    }

    static func testCheck(
        _ records: [TestRecord], revision: String, root: URL, service: GitWorkspaceService,
        leadRepository: URL? = nil, remoteSite: String? = nil,
    ) async throws -> Check {
        guard !records.isEmpty else {
            return Check(
                .check,
                "Tests prüfen",
                ["prüfen: kein Testbeleg „\(testRecordPrefix) Befehl | Ergebnis | Commit“"],
            )
        }
        var matching: [TestRecord] = []
        var others: [String] = []
        var missingInLead: [String] = []
        for record in records {
            guard let resolved = try await commit(record.commit, root: root, service: service) else {
                if let remoteSite {
                    missingInLead.append("prüfen: Commit \(LeadStateDigest.inlineData(record.commit)) "
                        + "nicht im Lead-Repo, Host \(remoteSite)")
                } else {
                    others.append(record.commit)
                }
                continue
            }
            if resolved == revision {
                if let leadRepository,
                   try await commit(record.commit, root: leadRepository, service: service) != revision {
                    missingInLead.append("prüfen: Commit \(LeadStateDigest.inlineData(record.commit)) "
                        + "nicht im Lead-Repo, Host \(remoteSite ?? "Remote")")
                } else {
                    matching.append(record)
                }
            } else {
                others.append(record.commit)
            }
        }
        let short = String(revision.prefix(10))
        let data = LeadStateDigest.inlineData
        let mismatch = missingInLead.prefix(3)
            + others.prefix(3).map { "prüfen: Testbeleg @\(data($0)) passt nicht zur Revision \(short)" }
        guard !matching.isEmpty else { return Check(.check, "Tests prüfen", Array(mismatch)) }
        let evidence = matching.prefix(3).map { "Testbeleg: \(data($0.command)) → \(data($0.result))" }
        return Check(mismatch.isEmpty ? .passed : .check, "Tests belegt @\(short)", evidence + mismatch)
    }
}
