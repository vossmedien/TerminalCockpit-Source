import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// Deterministic integration prechecks of a worker branch before the lead reviews it: does the branch
/// merge cleanly into the current default branch, do its changes stay in `owned_files` and look complete
/// (no placeholder lines, no file cut by 80 %), does the report
/// carry a test record for exactly the branch HEAD and, when UI files changed, a visual record. Only Git
/// read commands run (merge-tree may add unreachable objects); the Cockpit never builds or tests. Nothing
/// is blocked: deviations read "prüfen", a merge conflict reads "Fehler", and the lead decides.
public struct IntegrationPrecheck: Codable, Equatable, Sendable {
    public enum Verdict: String, Codable, Sendable {
        case passed = "ok", check = "prüfen", failed = "Fehler"
    }

    public struct Check: Codable, Equatable, Sendable {
        public let verdict: Verdict
        public let label: String
        public let details: [String]

        public init(_ verdict: Verdict, _ label: String, _ details: [String] = []) {
            self.verdict = verdict
            self.label = label
            self.details = details
        }
    }

    /// The source commit that was checked: the receipt's captured revision, never a later HEAD.
    public let revision: String?
    /// The merge target ref and the commit it pointed to; a stored conflict holds only for that commit.
    public let target: String?
    public let targetCommit: String?
    public let merge: Check
    public let diff: Check
    public let tests: Check
    /// Only when UI files changed; nil also in receipts written before the visual record existed.
    public let visual: Check?

    public init(
        revision: String?, target: String? = nil, targetCommit: String? = nil, merge: Check, diff: Check, tests: Check,
        visual: Check? = nil,
    ) {
        self.revision = revision
        self.target = target
        self.targetCommit = targetCommit
        self.merge = merge
        self.diff = diff
        self.tests = tests
        self.visual = visual
    }

    /// One line for the lead: "Vorchecks: Merge ok (…) / Diff ok / Tests belegt @abc1234 [/ Sicht belegt]".
    public var summary: String {
        "Vorchecks: " + [merge, diff, tests, visual].compactMap { $0?.label }.joined(separator: " / ")
    }

    /// Concrete deviations and context, capped; worker-supplied values stand in backticks as data.
    public var details: [String] {
        let all = merge.details + diff.details + tests.details + (visual?.details ?? [])
        guard all.count > Self.maxDetails else { return all }
        return Array(all.prefix(Self.maxDetails - 1)) + ["… und \(all.count - Self.maxDetails + 1) weitere"]
    }

    public var hasError: Bool {
        [merge, diff, tests].contains { $0.verdict == .failed }
    }

    static let testRecordPrefix = DelegationContract.testRecordPrefix
    static let visualRecordPrefix = DelegationContract.visualRecordPrefix
    /// Paths that steer every agent, the Cockpit's own roles/skills, its release gates or the repository
    /// itself; flagged unless `owned_files` names the changed path exactly.
    static let protectedPaths = [
        ".github/", ".gitmodules", ".gitattributes", "AGENTS.md", "CLAUDE.md", ".cockpit/", "Skills/", ".claude/",
        ".codex/", "Scripts/release-lease-check.py", "Scripts/build-release.sh", "project.yml",
    ]
    static let maxDetails = 8

    public struct TestRecord: Equatable, Sendable {
        public let command: String
        public let result: String
        public let commit: String
    }

    /// `Testbeleg: <Befehl> | <Ergebnis> | <Commit>` lines anywhere in the claims; malformed lines are skipped.
    public static func testRecords(in text: String) -> [TestRecord] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "-*•")))
            guard line.lowercased().hasPrefix(testRecordPrefix.lowercased()) else { return nil }
            // Only the last two separators count: a command may itself contain `|` (filters, pipelines).
            let parts = line.dropFirst(testRecordPrefix.count).split(separator: "|", omittingEmptySubsequences: false)
            let fields = (parts.count > 3 ? [parts.dropLast(2).joined(separator: "|")[...]] + parts.suffix(2) : parts)
                .map { $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "`"))) }
            guard fields.count == 3, !fields[0].isEmpty, !fields[1].isEmpty,
                  (7 ... 40).contains(fields[2].count), fields[2].allSatisfy(\.isHexDigit) else { return nil }
            return TestRecord(command: fields[0], result: fields[1], commit: fields[2].lowercased())
        }
    }

    /// `claims`: the report's summary, path and next step, or a correction's evidence lines.
    /// `revision`: the full source commit the receipt captured; the check is bound to it.
    public static func run(
        claims: String, ownedFiles: [String], provides: [String] = [], worktree: URL, revision: String,
        executor: any GitCommandExecuting,
        leadRepository: URL? = nil,
        remoteSite: String? = nil,
    ) async -> IntegrationPrecheck {
        let service = GitWorkspaceService(executor: executor)
        do {
            let root = try await URL(fileURLWithPath: service.text(worktree, ["rev-parse", "--show-toplevel"]))
            guard try await commit(revision, root: root, service: service) == revision else {
                let reason = remoteSite.map { "Commit nicht im Lead-Repo, Host \($0)" }
                    ?? "erfasste Revision \(revision.prefix(10)) nicht auffindbar"
                return unavailable(revision, reason)
            }
            let moved = try await service.text(root, ["rev-parse", "--verify", "HEAD"]) != revision
            let target = try await mergeTarget(root: root, service: service)
            let merge = try await leadAwareMerge(
                root: root, revision: revision, target: target, worktree: !moved,
                leadRepository: leadRepository, remoteSite: remoteSite, service: service,
            )
            // Same base as the merge; a failing diff read must not discard the merge result.
            let changed = try? await ReportFactCheck.changedFiles(
                root, service: service, targets: target.map { [$0.commit] }, revision: revision,
                includeWorktree: !moved,
            )
            let content = await safeContentLines(
                root: root, revision: revision, target: target, provides: provides, service,
            )
            let diff = changed.map { diffCheck(changed: $0, ownedFiles: ownedFiles, content: content) }
                ?? Check(.check, "Diff prüfen", ["prüfen: geänderte Dateien nicht bestimmbar"])
            let tests = try await testCheck(
                testRecords(in: claims), revision: revision, root: root, service: service,
                leadRepository: leadRepository, remoteSite: remoteSite,
            )
            return .init(
                revision: revision, target: target?.ref, targetCommit: target?.commit, merge: merge, diff: diff,
                tests: tests, visual: changed.flatMap { visualCheck(changed: $0, records: visualRecords(in: claims)) },
            )
        } catch {
            return unavailable(revision, error.localizedDescription)
        }
    }

    private static func leadAwareMerge(
        root: URL, revision: String, target: Target?, worktree: Bool?,
        leadRepository: URL?, remoteSite: String?, service: GitWorkspaceService,
    ) async throws -> Check {
        let merge = try await mergeCheck(root: root, revision: revision, target: target, worktree: worktree, service)
        if let leadRepository, try await commit(revision, root: leadRepository, service: service) != revision {
            let host = remoteSite ?? "Remote"
            return Check(
                merge.verdict == .failed ? .failed : .check, merge.label,
                merge.details + ["prüfen: Commit nicht im Lead-Repo, Host \(host)"],
            )
        }
        return merge
    }

    /// A stored conflict counts only against the target commit it was computed on. When the default
    /// branch moved, the merge is recomputed for the same source revision; diff and tests stay.
    /// Git failures keep the stored verdict.
    public static func refreshed(
        _ precheck: IntegrationPrecheck, worktree: URL, executor: any GitCommandExecuting,
    ) async -> IntegrationPrecheck {
        guard precheck.merge.verdict == .failed, let revision = precheck.revision else { return precheck }
        let service = GitWorkspaceService(executor: executor)
        do {
            let root = try await URL(fileURLWithPath: service.text(worktree, ["rev-parse", "--show-toplevel"]))
            let target = try await mergeTarget(root: root, service: service)
            guard target?.ref != precheck.target || target?.commit != precheck.targetCommit else { return precheck }
            let merge = try await mergeCheck(root: root, revision: revision, target: target, worktree: nil, service)
            return .init(
                revision: revision, target: target?.ref, targetCommit: target?.commit, merge: merge,
                diff: precheck.diff, tests: precheck.tests, visual: precheck.visual,
            )
        } catch {
            return precheck
        }
    }

    static func safeContentLines(
        root: URL, revision: String, target: Target?, provides: [String] = [], _ service: GitWorkspaceService,
    ) async -> [String] {
        do {
            return try await contentLines(
                root: root, revision: revision, target: target, provides: provides, service,
            )
        } catch {
            return ["prüfen: Inhalt nicht prüfbar (\(LeadStateDigest.inlineData(error.localizedDescription)))"]
        }
    }

    /// The committed change since the merge base with the target; nil without a target.
    static func contentLines(
        root: URL, revision: String, target: Target?, provides: [String] = [], _ service: GitWorkspaceService,
    ) async throws -> [String] {
        guard let target else { return [] }
        let base = try await service.text(root, ["merge-base", revision, target.commit])
        let content = try await content(root: root, base: base, revision: revision, service)
        return contentFindings(added: content.added, sizes: content.sizes)
            + interfaceFindings(provides: provides, added: content.added)
    }

    static func unavailable(_ revision: String, _ reason: String) -> IntegrationPrecheck {
        .init(
            revision: revision, merge: Check(.check, "Merge prüfen", ["prüfen: Vorchecks nicht möglich (\(reason))"]),
            diff: Check(.check, "Diff prüfen"), tests: Check(.check, "Tests prüfen"),
        )
    }

    static func commit(_ name: String, root: URL, service: GitWorkspaceService) async throws -> String? {
        let resolved = try await service.command(
            root, ["rev-parse", "--verify", "--quiet", "--end-of-options", name + "^{commit}"],
        )
        return resolved.status == 0 ? try GitWorkspaceParsing.text(resolved.stdout) : nil
    }
}

public extension IntegrationPrecheck {
    /// The hard gates: missing live evidence for deploy or host work (TC#344, `LiveEndState`), and a proven merge
    /// conflict of the reviewed revision refuses `accepted` in review;
    /// every other precheck stays a hint. A delivery acceptance is not gated, since integration may resolve it.
    static func acceptanceBlock(_ decision: LeadHandbackDecision, for receipt: LeadHandbackReceipt) -> String? {
        // TC#344: work on a deploy or host state is accepted against its observed live end state (`LiveEndState`).
        if receipt.deliverySubmission == nil, decision.sourceRevision == receipt.sourceRevision,
           let live = LiveEndState.refusal(
               accepting: decision.outcome == .accepted, criteria: receipt.contract.acceptanceCriteria,
               evidence: decision.evidence,
           ) {
            return live
        }
        guard decision.outcome == .accepted, receipt.deliverySubmission == nil,
              decision.sourceRevision == receipt.sourceRevision, let precheck = receipt.precheck,
              precheck.merge.verdict == .failed else { return nil }
        let conflict = precheck.merge.details.first { $0.hasPrefix("Fehler:") } ?? precheck.summary
        return "Vorcheck des Cockpits: accepted für Revision \(receipt.sourceRevision.prefix(10)) gesperrt. "
            + "\(conflict). Weg: changesRequested an den Worker (auf den Standardbranch aktualisieren, "
            + "Konflikt lösen, neue Revision melden)."
    }
}

public extension LeadHandbackReceipt {
    struct FactCheck: Codable, Equatable, Sendable {
        public let revision: String
        public let findings: [String]
        /// Missing in receipts written before the prechecks existed.
        public var precheck: IntegrationPrecheck?
    }

    /// The Cockpit's integration prechecks of the current revision; nil when they did not run.
    var precheck: IntegrationPrecheck? {
        factChecks?.last { $0.revision == sourceRevision }?.precheck
    }
}

public extension DelegationInbox {
    /// Replaces the precheck of the receipt's current revision (a refreshed merge); findings stay.
    func recordLeadHandbackPrecheck(
        digest: String, revision: String, precheck: IntegrationPrecheck,
    ) throws -> LeadHandbackReceipt {
        try withHandbackLock {
            guard var receipt = try leadHandback(digest: digest), receipt.sourceRevision == revision,
                  precheck.revision == revision else { throw LeadHandbackError.conflict }
            receipt.noteFactCheck(receipt.factCheck ?? [], revision: revision, precheck: precheck)
            try writeHandback(receipt)
            return receipt
        }
    }
}
