import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

/// TC#421: a Claude worker whose open turn writes nothing for `silence` hangs (11.12.2026: 4e42a2ff stood from
/// 20:51 UTC on an open API request, a note did not wake it, nobody noticed). Its delegation gets the attention line
/// `reason` (`DelegationInbox.noteWorkerAttention`), which `stallReason` carries to the lead pulse and wake
/// („Worker hängt: …“, `CockpitBoardPulse.signals`) and to `cockpit_delegation_status`; the line goes once the turn
/// moves again. A running tool (a long build) is no hang: Claude writes nothing while it runs. Ceiling: Claude
/// workers only (their transcript is read here); Codex and other runtimes keep the hourly stall guard.
enum CockpitHungWorkers {
    nonisolated static let silence: TimeInterval = 15 * 60
    nonisolated static let reasonPrefix = "Worker hängt:"
    nonisolated static var reason: String {
        "\(reasonPrefix) seit über \(Int(silence / 60)) Minuten keine Zeile im laufenden Turn (wartet auf die API)"
    }

    nonisolated static func isHung(_ transcript: ClaudeTranscript, now: Date) -> Bool {
        guard transcript.isWorking, transcript.pendingToolUseAt == nil, !transcript.isUsageLimited(at: now),
              !transcript.creditRefused, let last = transcript.modifiedAt ?? transcript.lastActivity
        else { return false }
        return now.timeIntervalSince(last) >= silence
    }

    /// The open sessions (lowercased ids) whose delegation carries the hang line. The board lead watch leaves them
    /// out of the live sessions: a hung worker is not working, so its project is not busy and its ticket waits for
    /// the lead, who is then woken with the „Worker hängt“ line (a pull-only signal woke nobody).
    nonisolated static func sessions(
        links: [SessionID: WorkerLink], externalLinks: [SessionID: ExternalWorkerLink],
        inbox: DelegationInbox = .standard,
    ) -> Set<String> {
        func hung(_ id: String) -> Bool {
            // Every link on each board pass, on the main actor: an unchanged receipt is not decoded again (#356).
            inbox.cachedExternalReceipt(id: id)?.attention?.hasPrefix(reasonPrefix) == true
        }
        let own = links.filter { hung($0.value.delegationID) }.map(\.key)
        let external = externalLinks.filter { hung($0.value.delegationID) }.map(\.key)
        return Set((own + external).map { $0.rawValue.uuidString.lowercased() })
    }

    /// Each worker delegation's last judgement in this app run; a write happens only when it changes, and the first
    /// sight of a moving worker clears a line an earlier run may have left.
    @MainActor static var judged: [String: Bool] = [:]
    /// The last pass's verdicts only: a worker that left monitoring drops out of the hourly count (TC#421).
    @MainActor static var current: [String: Bool] = [:]

    /// The writes this pass needs: `true` notes the hang, `false` clears it.
    @MainActor static func changes(_ hung: [String: Bool]) -> [String: Bool] {
        let changed = hung.filter { judged[$0.key] != $0.value }
        judged.merge(hung) { $1 }
        current = hung
        return changed
    }
}

extension ClaudeActivityMonitor {
    /// The pass's goal observations, then its hang judgement (TC#421) on the same reads.
    func publishGoalsAndHangs(_ reads: [(Target, ClaudeTranscript)], now: Date) {
        publishGoals(reads, now: now)
        noteHungWorkers(reads, now: now)
    }

    func noteHungWorkers(_ reads: [(Target, ClaudeTranscript)], now: Date, inbox: DelegationInbox = .standard) {
        let links = CockpitWorkerLinks.shared.links
        var hung: [String: Bool] = [:]
        for (target, transcript) in reads {
            guard let id = links[target.sessionID]?.delegationID
                ?? CockpitRemovedWorktrees.delegationID(ofWorktree: target.directory.path) else { continue }
            hung[id] = CockpitHungWorkers.isHung(transcript, now: now)
        }
        let writes = CockpitHungWorkers.changes(hung)
        guard !writes.isEmpty else { return }
        Task.detached(priority: .utility) {
            for (id, isHung) in writes {
                if isHung {
                    inbox.noteWorkerAttention(id: id, reason: CockpitHungWorkers.reason)
                    CockpitOrchestrationLog.logger.notice("worker \(id, privacy: .public) hangs: open turn silent")
                } else {
                    inbox.clearWorkerAttention(id: id, prefix: CockpitHungWorkers.reasonPrefix)
                }
            }
        }
    }
}
