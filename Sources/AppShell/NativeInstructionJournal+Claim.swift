import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI

extension NativeInstructionJournal {
    /// One place that names the exact source site when a claim conflicts.
    static func conflict(
        at file: String = #fileID, line: Int = #line, intent: String? = nil, logging: Bool = true,
    ) -> Failure {
        // Reconciliation probes a stuck record every few seconds; an unchanged, permanent mismatch
        // repeated 13 times a minute said nothing new and buried the real errors (27.10.2026).
        // A check of one record says so once a day: a line every 5 min named no record at all.
        let site = "\(file):\(line)"
        let key = intent.map { "\(site) \($0)" } ?? site
        if logging, ConflictLog.claimsLogLine(site: key, window: intent == nil ? 300 : 86400) {
            CockpitOrchestrationLog.logger.error(
                "journal conflict at \(site, privacy: .public) \(intent ?? "", privacy: .public)",
            )
        }
        return .conflictingIntent
    }

    /// The first field a planned launch no longer matches; nil when it still does.
    static func launchTargetMismatch(
        _ old: NativeInstructionReceipt, _ actual: NativeInstructionTarget,
    ) -> String? {
        if old.target.sessionID != actual.sessionID {
            return "sessionID"
        }
        if old.target.accountID != actual.accountID {
            return "accountID"
        }
        if old.target.projectID != actual.projectID {
            return "projectID"
        }
        if old.target.engineIdentifier != actual.engineIdentifier {
            return "engine"
        }
        if actual.runtimeRevision?.isEmpty != false {
            return "runtimeRevision"
        }
        if let observed = old.observedThreadID, observed != actual.threadID {
            return "thread"
        }
        return nil
    }

    /// The first field a stored claim no longer matches; nil when it is the same claim.
    static func claimMismatch(
        _ stored: NativeInstructionRecord, _ proposed: NativeInstructionRecord,
    ) -> String? {
        if let mismatch = claimIdentityMismatch(stored.receipt, proposed.receipt) {
            return mismatch
        }
        if stored.text != proposed.text {
            return "text"
        }
        if stored.senderIdentifier != proposed.senderIdentifier {
            return "sender"
        }
        if stored.workDraft != proposed.workDraft {
            return "workDraft"
        }
        return nil
    }

    private static func claimIdentityMismatch(
        _ have: NativeInstructionReceipt, _ want: NativeInstructionReceipt,
    ) -> String? {
        if have.payloadDigest != want.payloadDigest {
            return "payloadDigest"
        }
        if !sameClaimTarget(have, want) {
            return "target"
        }
        if have.authorizationID != want.authorizationID {
            return "authorizationID"
        }
        if have.authorizationScope != want.authorizationScope {
            return "authorizationScope"
        }
        if have.workerReportAuthority != want.workerReportAuthority {
            return "workerReportAuthority"
        }
        if have.launchPlan != want.launchPlan {
            return "launchPlan"
        }
        if have.goalRequest != want.goalRequest {
            return "goalRequest"
        }
        if have.projectLead != want.projectLead {
            return "projectLead"
        }
        return nil
    }
}

/// One unchanged conflict per source site is logged every few minutes: reconciliation probes a
/// record it cannot accept every few seconds, and the repetition buried every other error.
enum ConflictLog {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var lastLine: [String: Date] = [:]

    static func claimsLogLine(site: String, window: TimeInterval = 300, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let last = lastLine[site], now.timeIntervalSince(last) < window {
            return false
        }
        lastLine[site] = now
        return true
    }
}
