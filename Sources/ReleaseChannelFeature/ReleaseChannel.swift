import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// The release channel's rules as pure state transitions, applied inside `ReleaseChannelStore.mutate`.
/// Exactly one holder may own the lease; only the holder assembles, builds, rejects or completes a
/// candidate. A rejected candidate returns its entries to the queue with the reason.
public enum ReleaseChannel {
    public static func acquire(
        _ state: inout ReleaseChannelState, holder: String, minutes: Int, purpose: String?, now: Date,
        token: String = UUID().uuidString,
    ) throws -> ReleaseLease {
        if let lease = state.activeLease(at: now) {
            guard lease.holder == holder else { throw ReleaseChannelError.leaseHeld(lease.holder, lease.expiresAt) }
            return try heartbeat(&state, holder: holder, minutes: minutes, now: now)
        }
        let previous = state.lease?.holder
        let lease = ReleaseLease(
            holder: holder, token: token, acquiredAt: now, expiresAt: now.addingTimeInterval(Double(minutes) * 60),
            purpose: purpose,
        )
        state.lease = lease
        let detail = previous.map { "übernommen nach Ablauf von \($0)" } ?? "erworben"
        state.record("lease.acquire", actor: holder, detail: detail, at: now)
        return lease
    }

    public static func heartbeat(
        _ state: inout ReleaseChannelState, holder: String, minutes: Int, now: Date,
    ) throws -> ReleaseLease {
        var lease = try requireHolder(state, holder, now: now)
        lease.heartbeatAt = now
        lease.expiresAt = now.addingTimeInterval(Double(minutes) * 60)
        state.lease = lease
        return lease
    }

    public static func release(_ state: inout ReleaseChannelState, holder: String, now: Date) throws {
        try requireHolder(state, holder, now: now)
        state.lease = nil
        state.record("lease.release", actor: holder, detail: "freigegeben", at: now)
    }

    /// Hands the lease to `successor` with a fresh token; an open candidate stays bound to the lease.
    public static func transfer(
        _ state: inout ReleaseChannelState, holder: String, to successor: String, minutes: Int, now: Date,
    ) throws -> ReleaseLease {
        try requireHolder(state, holder, now: now)
        guard successor != holder, !successor.isEmpty else { throw ReleaseChannelError.invalid("to_holder") }
        let lease = ReleaseLease(
            holder: successor, token: UUID().uuidString, acquiredAt: now,
            expiresAt: now.addingTimeInterval(Double(minutes) * 60), purpose: state.lease?.purpose,
        )
        state.lease = lease
        state.record("lease.transfer", actor: holder, detail: "an \(successor) übergeben", at: now)
        return lease
    }

    @discardableResult
    static func requireHolder(_ state: ReleaseChannelState, _ holder: String, now: Date) throws -> ReleaseLease {
        guard let lease = state.activeLease(at: now) else { throw ReleaseChannelError.leaseMissing }
        guard lease.holder == holder else { throw ReleaseChannelError.leaseHeld(lease.holder, lease.expiresAt) }
        return lease
    }

    /// Adds or refreshes one branch. A branch already bound to an open candidate cannot change, and only
    /// its submitter or owner may refresh it for the same owner; another owner's entry stays untouched.
    /// Every enqueue starts without a gate receipt: only `recordGate` adds one, and a refresh drops the old one.
    public static func enqueue(_ state: inout ReleaseChannelState, _ entry: ReleaseQueueEntry, now: Date) throws
        -> ReleaseQueueEntry {
        guard !entry.evidence.isEmpty else { throw ReleaseChannelError.invalid("evidence") }
        var entry = entry
        entry.gate = nil
        entry.lastGateAttempt = nil
        if let index = state.queue.firstIndex(where: { $0.branch == entry.branch }) {
            let existing = state.queue[index]
            guard existing.owner == entry.owner, [existing.submittedBy, existing.owner].contains(entry.submittedBy)
            else { throw ReleaseChannelError.entryOwnedByOther(entry.branch, existing.owner) }
            guard existing.status == .queued else { throw ReleaseChannelError.entryInCandidate(entry.branch) }
            var updated = entry
            updated.id = state.queue[index].id
            state.queue[index] = updated
            state.record("queue.update", actor: entry.submittedBy, detail: "\(entry.branch) → \(entry.commit)", at: now)
            return updated
        }
        state.queue.append(entry)
        state.record("queue.enqueue", actor: entry.submittedBy, detail: "\(entry.branch) @ \(entry.commit)", at: now)
        return entry
    }

    /// Removes a queued entry; its submitter, owner or the lease holder may do this.
    public static func dequeue(_ state: inout ReleaseChannelState, entryID: String, actor: String, now: Date) throws {
        guard let index = state.queue.firstIndex(where: { $0.id == entryID || $0.branch == entryID }) else {
            throw ReleaseChannelError.entryMissing(entryID)
        }
        let entry = state.queue[index]
        guard entry.status == .queued else { throw ReleaseChannelError.entryInCandidate(entry.branch) }
        let holder = state.activeLease(at: now)?.holder
        guard [entry.submittedBy, entry.owner, holder].contains(actor) else {
            throw ReleaseChannelError.notPermitted
        }
        state.queue.remove(at: index)
        state.record("queue.dequeue", actor: actor, detail: entry.branch, at: now)
    }

    /// Removes queued entries whose content the base already holds (TC#346), each with its reason as a
    /// `queue.delivered` history line. An entry bound to a candidate and one without reason stay.
    @discardableResult
    public static func retireDelivered(
        _ state: inout ReleaseChannelState, reasons: [String: String], actor: String, now: Date,
    ) -> [ReleaseQueueEntry] {
        let retired = state.queue.filter { $0.status == .queued && reasons[$0.id] != nil }
        guard !retired.isEmpty else { return [] }
        let ids = Set(retired.map(\.id))
        state.queue.removeAll { ids.contains($0.id) }
        for entry in retired {
            let reason = reasons[entry.id] ?? ""
            state.record(
                "queue.delivered",
                actor: actor,
                detail: "\(entry.branch) @ \(entry.commit): \(reason)",
                at: now,
            )
        }
        return retired
    }

    /// Opens a candidate over the selected queued entries (default: all, in queue order). With the
    /// installed build number known, the default label is the next build not issued before and a numeric
    /// label must exceed the installed one; otherwise the default label is `c<n>`, which no build script
    /// takes for a build number.
    public static func beginCandidate(
        _ state: inout ReleaseChannelState, holder: String, label: String?, entryIDs: [String]?,
        configuration: ReleaseChannelConfiguration, baseCommit: String, installedBuild: Int? = nil, now: Date,
    ) throws -> (ReleaseCandidate, [ReleaseQueueEntry]) {
        try requireHolder(state, holder, now: now)
        guard !state.hasOpenCandidate else { throw ReleaseChannelError.candidateOpen(state.candidate?.label ?? "") }
        let queued = state.queue.filter { $0.status == .queued }
        let selected = entryIDs.map { ids in queued.filter { ids.contains($0.id) || ids.contains($0.branch) } }
            ?? queued
        guard !selected.isEmpty, selected.count == (entryIDs?.count ?? selected.count) else {
            throw ReleaseChannelError.invalid(selected.isEmpty ? "queue" : "entry_ids")
        }
        let (included, skipped) = gated(selected, configuration: configuration)
        guard !included.isEmpty else {
            throw ReleaseChannelError.noGreenGate(skipped.map { "\($0.branch): \($0.reason)" })
        }
        // The counter also passes every numeric label issued, so a rejected candidate's number is never reused.
        let name = label ?? installedBuild.map { String(max($0 + 1, state.nextCandidateNumber)) }
            ?? "c\(state.nextCandidateNumber)"
        guard isSafeLabel(name), (Int(name) ?? 0) < 1_000_000_000 else { throw ReleaseChannelError.invalid("label") }
        if let installedBuild, let number = Int(name), number <= installedBuild {
            throw ReleaseChannelError.buildNotNewer(name, installedBuild)
        }
        var candidate = ReleaseCandidate(
            id: UUID().uuidString, label: name, branch: configuration.candidateBranchPrefix + name,
            baseRef: configuration.base, baseCommit: baseCommit, entryIDs: included.map(\.id),
            createdBy: holder, createdAt: now,
        )
        candidate.skipped = skipped.isEmpty ? nil : skipped
        state.nextCandidateNumber = max(state.nextCandidateNumber, Int(name) ?? 0) + 1
        state.candidate = candidate
        for index in state.queue.indices where candidate.entryIDs.contains(state.queue[index].id) {
            state.queue[index].status = .inCandidate
            state.queue[index].candidateID = candidate.id
        }
        let left = skipped.isEmpty ? "" : ", ausgelassen: " + skipped.map(\.branch).joined(separator: ", ")
        state.record("candidate.begin", actor: holder, detail: "\(name): \(included.count) Einträge\(left)", at: now)
        return (candidate, included)
    }

    /// Returns every entry of the candidate to the queue and records the reason on the candidate and,
    /// when known, on the entry that caused it.
    public static func reject(
        _ state: inout ReleaseChannelState, candidateID: String, reason: String, culprit: String? = nil,
        actor: String, now: Date,
    ) throws {
        guard var candidate = state.candidate, candidate.id == candidateID, candidate.phase.isOpen else {
            throw ReleaseChannelError.candidateMissing
        }
        candidate.phase = .rejected
        candidate.reason = reason
        candidate.updatedAt = now
        state.candidate = candidate
        for index in state.queue.indices where state.queue[index].candidateID == candidateID {
            state.queue[index].status = .queued
            state.queue[index].candidateID = nil
            if culprit == nil || state.queue[index].id == culprit {
                state.queue[index].lastRejection = "Kandidat \(candidate.label): \(reason)"
            }
        }
        state.record("candidate.reject", actor: actor, detail: "\(candidate.label): \(reason)", at: now)
    }

    /// A holder's explicit rejection; the lease is checked under the same lock as the change.
    public static func rejectAsHolder(
        _ state: inout ReleaseChannelState, holder: String, candidateID: String, reason: String, now: Date,
    ) throws {
        try requireHolder(state, holder, now: now)
        try reject(&state, candidateID: candidateID, reason: reason, actor: holder, now: now)
    }

    /// The holder confirms delivery through the project's existing install path; the delivered
    /// entries leave the queue.
    public static func complete(
        _ state: inout ReleaseChannelState, holder: String, candidateID: String, revision: String?, now: Date,
    ) throws {
        try requireHolder(state, holder, now: now)
        guard var candidate = state.candidate, candidate.id == candidateID, candidate.phase == .built else {
            throw ReleaseChannelError.candidateNotBuilt
        }
        candidate.phase = .delivered
        candidate.deliveredRevision = revision ?? candidate.build?.builtHead
        candidate.updatedAt = now
        state.candidate = candidate
        state.queue.removeAll { $0.candidateID == candidateID }
        state.record("candidate.deliver", actor: holder, detail: candidate.label, at: now)
    }

    static func isSafeLabel(_ label: String) -> Bool {
        !label.isEmpty && label.count <= 40 && !label.hasPrefix("-") && !label.hasPrefix(".")
            && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }
}

public enum ReleaseChannelError: LocalizedError, Equatable {
    case notARepository(String)
    case storeUnavailable(String)
    case corruptState(String)
    case invalidConfiguration(String)
    case invalid(String)
    case leaseHeld(String, Date)
    case leaseMissing
    case notPermitted
    case entryMissing(String)
    case entryInCandidate(String)
    case entryOwnedByOther(String, String)
    case candidateOpen(String)
    case candidateMissing
    case candidateNotBuilt
    case buildNotNewer(String, Int)
    case gateCommitMismatch(String, String, String)
    case noGreenGate([String])
    case git(String)

    public var errorDescription: String? {
        switch self {
        case let .notARepository(path): "Kein Git-Projekt: \(path)"
        case let .storeUnavailable(path): "Release-Kanal nicht erreichbar: \(path)"
        case let .corruptState(path): "Release-Kanal-Zustand ist beschädigt: \(path)"
        case let .invalidConfiguration(path): "Ungültige Release-Konfiguration: \(path)"
        case let .invalid(field): "Das Feld „\(field)“ ist ungültig."
        case let .leaseHeld(holder, until):
            "Der Release-Besitz gehört \(holder) bis \(until.ISO8601Format()); Übergabe nur durch ihn."
        case .leaseMissing: "Kein aktiver eigener Release-Besitz; zuerst cockpit_release_lease acquire."
        case .notPermitted: "Nur Einreicher, Owner oder Release-Besitzer dürfen diesen Eintrag entfernen."
        case let .entryMissing(id): "Kein Warteschlangeneintrag \(id)."
        case let .entryInCandidate(branch): "\(branch) ist bereits im offenen Kandidaten gebunden."
        case let .entryOwnedByOther(branch, owner):
            "\(branch) ist bereits für \(owner) eingereiht; nur dessen Einreicher oder Owner darf ihn erneuern."
        case let .candidateOpen(label): "Kandidat \(label) ist noch offen; erst bauen, zurückweisen oder liefern."
        case .candidateMissing: "Kein passender offener Kandidat."
        case .candidateNotBuilt: "Nur ein erfolgreich gebauter Kandidat kann als geliefert gelten."
        case let .buildNotNewer(label, installed):
            "Label \(label) ist nicht größer als die installierte Buildnummer \(installed)."
        case let .gateCommitMismatch(branch, queued, receipt):
            "Gate-Beleg für \(receipt.prefix(12)) passt nicht zu \(branch) @ \(queued.prefix(12)); kein gültiger Beleg."
        case let .noGreenGate(skipped):
            "Kein Eintrag mit grünem Gate-Beleg für seinen Commit; ausgelassen: \(skipped.joined(separator: "; "))"
        case let .git(detail): "Git: \(detail)"
        }
    }
}
