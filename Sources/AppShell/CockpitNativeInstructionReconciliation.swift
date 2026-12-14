import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature

extension CockpitRootView {
    func reconcileNativeInstructions(now: Date = Date()) {
        let journal = NativeInstructionJournal.shared
        let candidates = journal.records.values.filter {
            (NativeInstructionJournal.needsWaitingAuthorization($0.receipt)
                || [.submitted, .unknown].contains($0.receipt.phase)
                || $0.receipt.needsGoalObservation && [.accepted, .resultSubmitted].contains($0.receipt.phase))
                && !journal.reconciling.contains($0.receipt.intentID)
                && now.timeIntervalSince(journal.lastReconciled[$0.receipt.intentID] ?? .distantPast) >= 30
        }
        // Sorts small keys, not records: the comparator hashed two intent IDs per comparison and the
        // sort moved whole records (~900 open ones; 1711 sample: ~70 ms per 5-s pass).
        let oldestFirst = candidates.indices
            .map { (journal.lastReconciled[candidates[$0].receipt.intentID] ?? .distantPast, $0) }
            .sorted { ($0.0, $0.1) < ($1.0, $1.1) }.prefix(4).map { candidates[$0.1] }
        for record in oldestFirst {
            let intentID = record.receipt.intentID
            journal.reconciling.insert(intentID)
            journal.lastReconciled[intentID] = now
            Task {
                defer { journal.reconciling.remove(intentID) }
                if NativeInstructionJournal.needsWaitingAuthorization(record.receipt) {
                    let target = await currentUnsentPeerTarget(record)
                    try? await journal.reconcileWaitingAuthorization(record, currentTarget: target)
                } else if record.canRetireLegacyThrottleNotice {
                    // Terminal informational outcome; never native acceptance of an input.
                    _ = try? await journal.retireLegacyThrottleNotice(record)
                } else {
                    _ = await reconcileNativeInstruction(intentID)
                }
            }
        }
    }

    /// Missing or changing runtime observations are temporary. Only a stable live target can
    /// prove that an unsent peer grant no longer belongs to this session's current binding.
    func currentUnsentPeerTarget(_ record: NativeInstructionRecord) async -> NativeInstructionTarget? {
        guard NativeInstructionJournal.isUnsentPeerInstruction(record),
              let session = workspaceSessions.first(where: { $0.id == record.receipt.target.sessionID }),
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
              lifecycle.isRunning, let pid = lifecycle.processIdentifier else { return nil }
        let before = await nativeInstructionTarget(session)
        guard before.runtimeRevision != nil else { return nil }
        let after = await nativeInstructionTarget(session)
        guard before == after, nativeTargetIsCurrent(session, lifecycle: lifecycle, pid: pid) else { return nil }
        return after
    }

    @discardableResult
    func reconcileNativeInstruction(_ intentID: String) async -> Bool {
        let journal = NativeInstructionJournal.shared
        if let receipt = journal.records[intentID]?.receipt,
           [.accepted, .resultSubmitted, .verified].contains(receipt.phase) {
            await observeNativeGoalInstruction(intentID)
            return true
        }
        // The parent's current conversation decides only what is still open.
        if let record = journal.records[intentID], await reportCannotSettle(record) {
            return false
        }
        guard let record = journal.records[intentID],
              [.sending, .submitted, .unknown].contains(record.receipt.phase),
              let sendingAt = record.receipt.sendingAt else { return false }
        let session = workspaceSessions.first(where: { $0.id == record.receipt.target.sessionID })
        guard !record.receipt.isHeldPeerBrief else {
            return await reconcileHeldPeerBrief(record, session: session, sendingAt: sendingAt)
        }
        guard let session, session.accountID == record.receipt.target.accountID,
              session.projectID == record.receipt.target.projectID,
              let threadID = session.threadID else { return false }
        let expected = record.receipt.target.threadID ?? record.receipt.observedThreadID
        let targetMatches = if let expected {
            threadID == expected
        } else {
            await Self.matchesNativeTarget(record.receipt, actual: nativeInstructionTarget(session))
        }
        guard targetMatches, let turnID = try? await provenTurnID(record, session: session, since: sendingAt),
              await !reportCannotSettle(record) else { return false }
        do {
            try await journal.transition(
                intentID, to: .accepted, detail: "Die native Session hat die Eingabe angenommen.",
                observedThreadID: threadID, nativeTurnID: turnID,
            )
            await observeNativeGoalInstruction(intentID)
            return true
        } catch { return false }
    }

    /// A report whose parent or handover is gone can never settle: the stale rule closes it once
    /// instead of a conflict line on every pass (1.11.2026).
    private func reportCannotSettle(_ record: NativeInstructionRecord) async -> Bool {
        guard Self.workerReportProbeApplies(record.receipt),
              (try? workerReportAuthority(for: record, logging: false)) == nil else { return false }
        await retireUndeliverableWorkerReport(record)
        return true
    }

    /// Only an unsent or unproven report is still asked about; a closed one keeps its result.
    static func workerReportProbeApplies(_ receipt: NativeInstructionReceipt) -> Bool {
        receipt.authorizationScope == "worker-report"
            && [.waiting, .sending, .submitted, .unknown].contains(receipt.phase)
    }

    /// The parent tile or its handover is gone, so the report can never settle. The existing stale
    /// rule closes it once, with its reason, instead of a conflict line on every pass (1.11.2026).
    private func retireUndeliverableWorkerReport(_ record: NativeInstructionRecord) async {
        guard record.receipt.canRetireAsStale(at: Date()) else { return }
        _ = try? await NativeInstructionJournal.shared.retireStale(record)
    }

    /// No proof yet: a worker brief may have been lost by a restart or a stall (`CockpitUndeliveredBriefs`).
    private func provenTurnID(
        _ record: NativeInstructionRecord, session: WorkspaceSession, since: Date,
    ) async throws -> String? {
        let turnID = try await nativeInstructionTurnID(record, session: session, since: since)
        if turnID == nil {
            await recoverUndeliveredBrief(record, session: session)
        }
        return turnID
    }

    func nativeInstructionTurnID(
        _ record: NativeInstructionRecord, session: WorkspaceSession, since: Date,
    ) async throws -> String? {
        guard let threadID = session.threadID else { return nil }
        if session.isClaudeSession {
            return await claudeTurnID(record, session: session, threadID: threadID, since: since)
        }
        if let scope = record.receipt.authorizationScope,
           let check = NativeInstructionJournal.shared.acceptances[scope],
           let accepted = await check(record.receipt), accepted.threadID == threadID {
            return accepted.turnID
        }
        guard let sessionCommands else { return nil }
        return try await sessionCommands.nativeTurnAcceptingInput(
            accountID: session.accountID, threadID: threadID, text: record.text, since: since,
            excludingTurnIDs: record.receipt.baselineTurnIDs ?? [],
            nativeTargetTurnID: record.receipt.nativeTargetTurnID,
            clientUserMessageID: record.receipt.nativeTargetTurnID == nil
                ? nil : record.receipt.receiptID.uuidString,
        )
    }
}

extension NativeInstructionJournal {
    static func needsWaitingAuthorization(_ receipt: NativeInstructionReceipt) -> Bool {
        receipt.phase == .waiting && (
            ["session-note", "external-note", "lead-handback"].contains(receipt.authorizationScope)
                || receipt.authorizationScope == "worker-handoff" && receipt.launchState == .bound
        )
    }

    static func isUnsentPeerInstruction(_ record: NativeInstructionRecord) -> Bool {
        let receipt = record.receipt
        return record.senderIdentifier == SessionInputSender.peer.rawValue && receipt.phase == .waiting
            && ["session-note", "external-note", "lead-handback"].contains(receipt.authorizationScope)
            && receipt.authorizationID != nil && receipt.launchPlan == nil
            && receipt.sendingAt == nil && receipt.baselineTurnIDs == nil
            && receipt.nativeTargetTurnID == nil && receipt.nativeTurnID == nil
    }

    /// Settle only a conclusively unsent original grant, retaining its target, payload and receipt.
    /// This never transfers authority or removes a queue entry; ordinary terminal handling does that.
    func rejectObsoleteUnsentPeer(
        _ record: NativeInstructionRecord, currentTarget: NativeInstructionTarget?,
    ) async throws -> Bool {
        guard Self.isUnsentPeerInstruction(record), let actual = currentTarget,
              actual.sessionID == record.receipt.target.sessionID,
              actual.threadID != nil, actual.runtimeRevision != nil,
              record.receipt.target.threadID != nil, record.receipt.dispatchRuntimeRevision != nil,
              !CockpitRootView.matchesNativeTarget(record.receipt, actual: actual) else { return false }
        try await transition(
            record.receipt.intentID, to: .rejected,
            detail: "PEER_TARGET_BINDING_CHANGED: Die ungesendete Originalnotiz gehört nicht mehr "
                + "zur aktuellen Zielbindung.",
            expectedReceipt: record.receipt,
        )
        return true
    }

    /// Validate waiting notes and already bound handoffs even if their tile has gone. A revoked
    /// handoff cannot reserve capacity forever. This grants no launch, send, or queue reorder.
    func reconcileWaitingAuthorization(
        _ record: NativeInstructionRecord, currentTarget: NativeInstructionTarget? = nil,
    ) async throws {
        let receipt = record.receipt
        guard Self.needsWaitingAuthorization(receipt), let scope = receipt.authorizationScope else { return }
        if try await rejectObsoleteUnsentPeer(record, currentTarget: currentTarget) {
            return
        }
        let readiness = await authorizations[scope]?(receipt)
            ?? .wait("Die aktuelle Versandberechtigung wird noch verbunden.")
        let phase: NativeInstructionReceipt.Phase
        let detail: String
        switch readiness {
        case .ready: return
        case let .wait(reason):
            guard receipt.detail != reason else { return }
            phase = .waiting
            detail = reason
        case let .reject(reason):
            phase = .rejected
            detail = reason
        }
        try await transition(receipt.intentID, to: phase, detail: detail, expectedReceipt: receipt)
    }
}

/// Claude records a bracketed paste between `<pasted_content id="…">` tags. A native user record
/// proves a sent instruction when it is exactly that text, or exactly one such wrapper with the
/// same id on both tags around exactly that text, with nothing but line breaks outside it.
enum ClaudeInstructionRecord {
    static func proves(_ record: String, sent text: String) -> Bool {
        if record == text {
            return true
        }
        let wrapped = record.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains("pasted_content"),
              let open = wrapped.range(of: #"\A<pasted_content id="[^"\n]*">"#, options: .regularExpression)
        else { return false }
        let id = wrapped[open].dropFirst(#"<pasted_content id=""#.count).dropLast(2)
        return wrapped == "<pasted_content id=\"\(id)\">\n\(text)\n</pasted_content id=\"\(id)\">"
    }

    /// A paste Claude split into several `<pasted_content>` blocks with whitespace seams still proves the
    /// brief when nothing but frame tags and whitespace differ, the hook digest's rule. A record holding only
    /// part of it does not: worker f4bc7d9f got 2 965 of 9 324 characters (13.11.2026), a brief without
    /// its contract and report lines.
    static func carries(_ record: String, brief text: String) -> Bool {
        let brief = normalized(text)
        return !brief.isEmpty && (normalized(record) == brief || ClaudePeerEnvelope.referencedText(in: record) == text)
    }

    /// A record holding a piece of the brief, as Claude keeps of a paste it cut: no proof, but the worker has
    /// that piece, so the brief is not sent again over it. Short records (a note, "weiter") never count.
    static func holdsPart(_ record: String, of text: String) -> Bool {
        let part = normalized(record)
        return part.count >= minimumPart && normalized(text).contains(part)
    }

    static let minimumPart = 40

    private static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: #"</?pasted_content id="[^"\n]*">"#, with: "", options: .regularExpression)
            .filter { !$0.isWhitespace }
    }
}

/// Forward scans for submitted Claude instructions. Each receipt resumes where its last scan of
/// the same transcript stopped, so a long transcript is read once, not on every reconciliation.
@MainActor
final class ClaudeAcceptanceScans {
    static let shared = ClaudeAcceptanceScans()
    private var resume: [UUID: (path: String, offset: UInt64)] = [:]

    func recordID(proving text: String, for receipt: UUID, in url: URL, since: Date) async -> String? {
        let start = resume[receipt].flatMap { $0.path == url.path ? $0.offset : nil } ?? 0
        let scan = await Task.detached(priority: .utility) {
            ClaudeTranscript.firstUserRecord(in: url, from: start, since: since) {
                ClaudeInstructionRecord.proves($0, sent: text)
            }
        }.value
        // A queued prompt (no record ID yet) resumes behind its window, where its record follows.
        resume[receipt] = scan.match?.recordID == nil ? (url.path, scan.nextOffset) : nil
        return scan.match?.recordID
    }
}
