import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// The candidate's freeze record, written automatically when the queue merged cleanly. It replaces
/// the hand-written `candidate-<n>-freeze.json`: base, exact content head/tree and, per package, the
/// queued commit, its merge commit, owner, lead acceptance and evidence.
struct ReleaseFreeze: Encodable {
    struct Base: Encodable {
        let ref: String
        let commit: String
    }

    struct Package: Encodable {
        let branch: String
        let commit: String
        let mergeCommit: String?
        let owner: String
        let acceptedBy: String
        let submittedBy: String
        let evidence: [String]
    }

    let generatedBy = "Terminal Cockpit release channel (ADR 0041)"
    let candidate: String
    let candidateID: String
    let candidateBranch: String
    let releaseOwner: String
    let frozenAtUTC: Date
    let base: Base
    let contentHead: String
    let contentTree: String
    let packages: [Package]
    let notIncluded: [String]
    let open = [
        "Build über den konfigurierten Projektbefehl (cockpit_release_candidate build)",
        "Installation über den bestehenden Projektweg",
        "Live-Prüfung je Owner",
    ]

    init(
        candidate: ReleaseCandidate, holder: String, head: String, tree: String, entries: [ReleaseQueueEntry],
        merges: [String: String], notIncluded: [ReleaseQueueEntry], frozenAt: Date,
    ) {
        self.candidate = candidate.label
        candidateID = candidate.id
        candidateBranch = candidate.branch
        releaseOwner = holder
        frozenAtUTC = frozenAt
        base = Base(ref: candidate.baseRef, commit: candidate.baseCommit)
        contentHead = head
        contentTree = tree
        packages = entries.map { entry in
            Package(
                branch: entry.branch, commit: entry.commit, mergeCommit: merges[entry.id], owner: entry.owner,
                acceptedBy: entry.acceptedBy, submittedBy: entry.submittedBy, evidence: entry.evidence,
            )
        }
        self.notIncluded = notIncluded.map { "\($0.branch)@\($0.commit.prefix(12))" }
    }

    func encoded() throws -> Data {
        try ReleaseChannelStore.encoder.encode(self)
    }
}

public extension ReleaseChannel {
    static func markFrozen(
        _ state: inout ReleaseChannelState, candidateID: String, worktree: String, head: String, tree: String,
        freezePath: String, now: Date,
    ) throws -> ReleaseCandidate {
        guard var candidate = state.candidate, candidate.id == candidateID, candidate.phase == .assembling else {
            throw ReleaseChannelError.candidateMissing
        }
        candidate.phase = .frozen
        candidate.worktreePath = worktree
        candidate.contentHead = head
        candidate.contentTree = tree
        candidate.freezePath = freezePath
        candidate.updatedAt = now
        state.candidate = candidate
        state.record("candidate.freeze", actor: candidate.createdBy, detail: "\(candidate.label) @ \(head)", at: now)
        return candidate
    }

    /// Binds a build run to the frozen candidate; only the lease holder may start it.
    static func startBuild(
        _ state: inout ReleaseChannelState, holder: String, candidateID: String, record: ReleaseBuildRecord,
        now: Date,
    ) throws -> ReleaseCandidate {
        try requireHolder(state, holder, now: now)
        guard var candidate = state.candidate, candidate.id == candidateID, candidate.phase == .frozen else {
            throw ReleaseChannelError.candidateMissing
        }
        candidate.phase = .building
        candidate.build = record
        candidate.updatedAt = now
        state.candidate = candidate
        state.record("candidate.build", actor: holder, detail: candidate.label, at: now)
        return candidate
    }

    static func attachBuildProcess(_ state: inout ReleaseChannelState, candidateID: String, processID: Int32) {
        guard state.candidate?.id == candidateID, state.candidate?.phase == .building else { return }
        state.candidate?.build?.processID = processID
        state.candidate?.build?.processStart = ProcessTable.startTime(of: processID)
    }

    /// Records that a rejected candidate's running build was stopped, and when, in its history.
    static func recordBuildStop(
        _ state: inout ReleaseChannelState, candidateID: String, detail: String, actor: String, now: Date,
    ) {
        if state.candidate?.id == candidateID, state.candidate?.build != nil,
           state.candidate?.build?.finishedAt == nil {
            state.candidate?.build?.finishedAt = now
        }
        state.record("candidate.build.stop", actor: actor, detail: detail, at: now)
    }

    /// Exit 0 with the candidate content unchanged marks it built; anything else rejects it.
    static func finishBuild(
        _ state: inout ReleaseChannelState, candidateID: String, exitStatus: Int32, head: String?, tree: String?,
        actor: String, now: Date,
    ) throws {
        guard var candidate = state.candidate, candidate.id == candidateID, candidate.phase == .building else {
            throw ReleaseChannelError.candidateMissing
        }
        candidate.build?.finishedAt = now
        candidate.build?.exitStatus = exitStatus
        candidate.build?.builtHead = head
        candidate.build?.builtTree = tree
        candidate.updatedAt = now
        state.candidate = candidate
        let log = candidate.build?.logPath ?? ""
        guard exitStatus == 0 else {
            return try reject(
                &state, candidateID: candidateID, reason: "Build mit Status \(exitStatus) beendet, Log \(log)",
                actor: actor, now: now,
            )
        }
        guard head == candidate.contentHead, tree == candidate.contentTree else {
            return try reject(
                &state, candidateID: candidateID, reason: "Kandidateninhalt während des Builds verändert",
                actor: actor, now: now,
            )
        }
        state.candidate?.phase = .built
        state.record("candidate.built", actor: actor, detail: "\(candidate.label) @ \(head ?? "")", at: now)
    }

    /// A Git branch name the channel accepts: `git check-ref-format`-safe subset, never an option.
    static func isSafeBranch(_ branch: String) -> Bool {
        let allowed = branch.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_./+".contains($0)) }
        return allowed && !branch.isEmpty && branch.count <= 200 && !branch.hasPrefix("-")
            && !branch.hasPrefix("/") && !branch.hasSuffix("/") && !branch.hasSuffix(".lock")
            && !branch.contains("..") && !branch.contains("//")
    }
}
