import CockpitInboxFeature
import CoreDomain
import Foundation
import InstructionFeature
import OrchestrationFeature
import ProjectFeature

extension CockpitLeadHandbackObservation {
    struct JournalDigest: Equatable {
        var count: Int
        var combinedXOR: Int
        var combinedSum: Int
    }

    struct TilePlaceSnapshot: Sendable {
        let accountID: AccountID
        let effectiveHistoryAccountID: AccountID
        let threadID: String?
        let path: String
    }

    struct RetryFingerprintInput: Sendable {
        let receipt: LeadHandbackReceipt
        let tiles: [TilePlaceSnapshot?]
        let lead: ProjectLeadBinding?
        let intents: [String]
    }

    private static let handbackScopes: Set<String> = [
        "lead-handback",
        "session-note",
        "external-note",
        ProjectLeadBinding.instructionScope,
        ProjectLeadBinding.userInstructionScope,
    ]

    static func journalDigest(
        _ records: [String: NativeInstructionRecord], hasReceipts: Bool,
    ) -> JournalDigest {
        var count = 0
        var combinedXOR = 0
        var combinedSum = 0
        for record in records.values {
            let scope = record.receipt.authorizationScope
            let relevant = scope == "lead-handback" || (hasReceipts && scope.map(handbackScopes.contains) == true)
            guard relevant else { continue }
            var hasher = Hasher()
            hasher.combine(record.receipt.intentID)
            hasher.combine(record.receipt.revision)
            hasher.combine(record.receipt.phase.rawValue)
            hasher.combine(record.receipt.nativeTurnID)
            hasher.combine(record.receipt.updatedAt.timeIntervalSince1970)
            hasher.combine(scope)
            let value = hasher.finalize()
            count += 1
            combinedXOR ^= value
            combinedSum &+= value
        }
        return JournalDigest(count: count, combinedXOR: combinedXOR, combinedSum: combinedSum)
    }

    static func handleJournalChange() {
        let current = journalDigest(
            NativeInstructionJournal.shared.records,
            hasReceipts: !receipts.isEmpty,
        )
        observeJournal()
        guard current != lastJournalDigest else { return }
        lastJournalDigest = current
        signal()
    }

    static func fingerprintInputs(
        _ handbacks: [LeadHandbackReceipt],
        sessions: [WorkspaceSession],
        rebind: (LeadHandbackReceipt) -> LeadHandbackReceipt?,
        projectLead: (ProjectID) -> ProjectLeadBinding?,
    ) -> [RetryFingerprintInput] {
        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return handbacks.map { observed in
            let receipt = rebind(observed) ?? observed
            let tiles = [receipt.lead, receipt.origin].map { binding in
                byID[binding.identity.sessionID].map {
                    TilePlaceSnapshot(
                        accountID: $0.accountID, effectiveHistoryAccountID: $0.effectiveHistoryAccountID,
                        threadID: $0.threadID, path: $0.path,
                    )
                }
            }
            return .init(
                receipt: receipt, tiles: tiles, lead: projectLead(receipt.lead.identity.projectID),
                intents: intentIDs(for: receipt),
            )
        }
    }

    /// A native change of a handback's lead or origin conversation retries it at once; true when one is affected.
    static func retryNow(after event: OrchestrationRuntimeEvent) -> Bool {
        let affected = receipts.filter { receipt in
            switch event {
            case let .changed(account, thread):
                [receipt.lead, receipt.origin].contains {
                    $0.identity.accountID == account && $0.identity.threadID == thread
                }
            case let .resyncRequired(account), let .unavailable(account):
                receipt.lead.identity.accountID == account || receipt.origin.identity.accountID == account
            }
        }
        for receipt in affected {
            retries.recordSuccess(receipt.retryKey)
        }
        return !affected.isEmpty
    }

    /// After a system wake every waiting handback retries on the next pass.
    static func retryAllNow() {
        retries = .init()
    }

    static func intentIDs(for receipt: LeadHandbackReceipt) -> [String] {
        let view = CockpitRootView.self
        return [
            "worker-handoff:" + receipt.delegationID,
            receipt.sourceIntentID,
            view.leadHandbackIntent("review", receipt),
            view.leadHandbackIntent("delivery", receipt),
            view.leadHandbackDecisionIntent(receipt),
        ]
    }

    /// Per native thread, how many journal records target it and when one last changed.
    nonisolated static func threadActivity(_ records: [String: NativeInstructionRecord]) -> [String: String] {
        var latest: [String: (count: Int, updated: Date)] = [:]
        for record in records.values {
            guard let thread = record.receipt.target.threadID else { continue }
            let known = latest[thread] ?? (0, .distantPast)
            latest[thread] = (known.count + 1, max(known.updated, record.receipt.updatedAt))
        }
        return latest.mapValues { "\($0.count)@\($0.updated.timeIntervalSince1970)" }
    }

    /// What the authority reads, cheaply: the receipt's state (not `attention`), both tiles, lead, and journal.
    static func retryFingerprint(
        _ receipt: LeadHandbackReceipt, tiles: [WorkspaceSession?], lead: ProjectLeadBinding?,
        records: [String: NativeInstructionRecord], activity: [String: String],
    ) -> String {
        let input = RetryFingerprintInput(
            receipt: receipt,
            tiles: tiles.map {
                $0.map {
                    TilePlaceSnapshot(
                        accountID: $0.accountID, effectiveHistoryAccountID: $0.effectiveHistoryAccountID,
                        threadID: $0.threadID, path: $0.path,
                    )
                }
            },
            lead: lead,
            intents: intentIDs(for: receipt),
        )
        return computeRetryFingerprint(input, records: records, activity: activity)
    }

    nonisolated static func computeRetryFingerprint(
        _ input: RetryFingerprintInput,
        records: [String: NativeInstructionRecord],
        activity: [String: String],
    ) -> String {
        let receipt = input.receipt
        let own = String(describing: (
            receipt.lead, receipt.previousLeads?.count, receipt.sourceRevision, receipt.evidence.count,
            receipt.deliverySubmission, receipt.decisions.count, receipt.factChecks?.count,
            receipt.milestoneHistory.sorted { $0.key < $1.key },
        ))
        let places: [String] = input.tiles.map {
            $0.map { String(describing: ($0.accountID, $0.effectiveHistoryAccountID, $0.threadID, $0.path)) } ?? "-"
        }
        let turns: [String] = input.intents.map {
            records[$0].map { "\($0.receipt.phase)/\($0.receipt.nativeTurnID ?? "")" } ?? "-"
        }
        let threads: [String] = [receipt.lead, receipt.origin]
            .map { $0.identity.threadID.flatMap { activity[$0] } ?? "-" }
        return ([own, String(describing: input.lead)] + places + turns + threads).joined(separator: "#")
    }
}

extension LeadHandbackReceipt {
    var retryKey: LeadHandbackRetryBackoff.Key {
        .init(session: origin.identity.sessionID, record: "lead-handback:" + reportDigest)
    }
}
