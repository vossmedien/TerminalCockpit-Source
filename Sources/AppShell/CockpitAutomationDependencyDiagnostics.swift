import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import Diagnostics
import Foundation
import MailboxFeature
import ReleaseChannelFeature
import SchedulingFeature

/// Passive composition of existing records. Capture time never replaces a source timestamp.
struct CockpitAutomationDependencyDiagnostics {
    struct StoredRun: Identifiable {
        let id: String
        let title: String
        let status: ScheduledRun.Status
        let updatedAt: Date?
        let receiptID: String?
    }

    let snapshot: DependencyDiagnosticSnapshot
    let runs: [StoredRun]
    let runsAreLimited: Bool
    let sourceName: String?
    let sourceID: String?
    let accountID: String?
    let mailboxID: String?
    let readerState: MailboxPresentationState?
    let historicalMailReadAt: Date?
    let historicalMailReference: MailMessageReference?

    @MainActor static func capture(
        scheduling: SchedulingController, mailbox: MailboxController?, now: Date,
        records: [String: NativeInstructionRecord]? = nil,
    ) -> Self {
        let message = boundMailMessage(mailbox)
        let stored = Array(scheduling.runs.prefix(200)).sorted { timestamp($0) > timestamp($1) }
        let displayed = Array(stored.prefix(6))
        let snapshot = diagnosticSnapshot(
            message: message, runs: displayed, records: records ?? NativeInstructionJournal.shared.records, now: now,
        )
        return .init(
            snapshot: snapshot,
            runs: displayed.map {
                .init(
                    id: $0.id, title: $0.actionSnapshot.title, status: $0.status,
                    updatedAt: $0.updatedAt.timeIntervalSince1970.isFinite ? $0.updatedAt : nil,
                    receiptID: $0.receiptID,
                )
            },
            runsAreLimited: scheduling.runs.count > 6,
            sourceName: mailbox?.programs.first { $0.id == mailbox?.selectedSourceID }?.displayName,
            sourceID: mailbox?.selectedSourceID?.rawValue, accountID: mailbox?.selectedAccountID,
            mailboxID: mailbox?.selectedMailboxID, readerState: mailbox?.state,
            historicalMailReadAt: snapshot.rows.first { $0.key.kind == .mailSource }?.observedAt,
            historicalMailReference: message?.reference,
        )
    }

    @MainActor private static func boundMailMessage(_ mailbox: MailboxController?) -> MailMessageSnapshot? {
        guard let mailbox, mailbox.state == .ready,
              let message = mailbox.focusedMessage,
              message.reference.sourceID == mailbox.selectedSourceID,
              mailbox.selectedAccountID == nil || mailbox.selectedAccountID == message.reference.accountID,
              mailbox.selectedMailboxID == nil || mailbox.selectedMailboxID == message.reference.mailboxID else {
            return nil
        }
        return message
    }

    static func diagnosticSnapshot(
        message: MailMessageSnapshot?, runs: [ScheduledRun], records: [String: NativeInstructionRecord], now: Date,
    ) -> DependencyDiagnosticSnapshot {
        var native = runs.prefix(6).flatMap { nativeRows($0, records: records, now: now) }
        if runs.isEmpty {
            native = DependencyDiagnosticProjection.project(requested: [
                .init(kind: .nativeRuntime, scopeID: "automation-panel"),
                .init(kind: .nativeDelivery, scopeID: "automation-panel"),
            ], observations: [], now: now).rows
        }
        let keys = [
            DependencyDiagnosticKey(kind: .mailSource, scopeID: "automation-mail-selection"),
            DependencyDiagnosticKey(kind: .companionRelay, scopeID: "automation-panel"),
        ]
        let projected = DependencyDiagnosticProjection.project(requested: keys, observations: [], now: now)
        guard let message else {
            return .init(
                capturedAt: projected.capturedAt,
                rows: native + projected.rows,
                isTruncated: projected.isTruncated,
            )
        }
        let validDate = message.observedAt.timeIntervalSince1970.isFinite
            && now.timeIntervalSince1970.isFinite && message.observedAt <= now
        let rows = projected.rows.map { row -> DependencyDiagnosticRow in
            guard row.key.kind == .mailSource else { return row }
            // The reader provides no expiry contract. Preserve history without inventing an expiry or availability.
            return .init(
                key: row.key, state: .unknown, source: .mailReader,
                reason: validDate ? .missingObservation : .invalidObservation,
                observedAt: validDate ? message.observedAt : nil, expiresAt: nil,
            )
        }
        return .init(capturedAt: projected.capturedAt, rows: native + rows, isTruncated: projected.isTruncated)
    }

    private static func nativeRows(
        _ run: ScheduledRun, records: [String: NativeInstructionRecord], now: Date,
    ) -> [DependencyDiagnosticRow] {
        let missingKeys: [DependencyDiagnosticKey] = [
            .init(kind: .nativeRuntime, scopeID: "run." + scopeID(run.id)),
            .init(kind: .nativeDelivery, scopeID: "run." + scopeID(run.id)),
        ]
        guard let record = records[run.id] else {
            return DependencyDiagnosticProjection.project(requested: missingKeys, observations: [], now: now).rows
        }
        let receipt = record.receipt
        guard receiptMatches(receipt, run: run) else {
            return missingKeys.map {
                .init(
                    key: $0,
                    state: .unknown,
                    source: nil,
                    reason: .invalidObservation,
                    observedAt: nil,
                    expiresAt: nil,
                )
            }
        }
        let keys = nativeKeys(receipt, run: run)
        let validDate = receipt.updatedAt.timeIntervalSince1970.isFinite
            && now.timeIntervalSince1970.isFinite && receipt.updatedAt <= now
        return DependencyDiagnosticProjection.project(requested: keys, observations: [], now: now).rows.map {
            let valid = validDate && $0.reason != .invalidObservation
            return .init(
                key: $0.key, state: .unknown, source: .nativeReceipt,
                reason: valid ? ($0.key.kind == .nativeRuntime ? .missingObservation : deliveryReason(receipt.phase))
                    : .invalidObservation,
                observedAt: valid ? receipt.updatedAt : nil, expiresAt: nil,
            )
        }
    }

    private static func nativeKeys(
        _ receipt: NativeInstructionReceipt, run: ScheduledRun,
    ) -> [DependencyDiagnosticKey] {
        let target = receipt.target
        let thread = receipt.observedThreadID ?? target.threadID
        let targetScope = "session.\(target.sessionID.rawValue.uuidString)"
            + ".account.\(target.accountID.rawValue.uuidString)"
            + ".project.\(target.projectID.rawValue.uuidString)"
            + (thread.map { ".thread." + scopeID($0) } ?? "")
            + ".receipt.\(receipt.receiptID.uuidString)"
        return [
            .init(kind: .nativeRuntime, scopeID: targetScope),
            .init(
                kind: .nativeDelivery,
                scopeID: "run." + scopeID(run.id) + ".receipt.\(receipt.receiptID.uuidString)",
            ),
        ]
    }

    private static func receiptMatches(_ receipt: NativeInstructionReceipt, run: ScheduledRun) -> Bool {
        guard receipt.intentID == run.id,
              run.receiptID.map({ UUID(uuidString: $0) == receipt.receiptID }) ?? true,
              run.actionSnapshot.execution.accountID.map({ $0 == receipt.target.accountID }) ?? true,
              run.actionSnapshot.execution.provider.map({
                  receipt.target.engineIdentifier == ($0 == "claude" ? "claude" : "codex")
              }) ?? true,
              receipt.target.threadID.map({ receipt.observedThreadID == nil || receipt.observedThreadID == $0 }) ?? true
        else { return false }
        switch run.actionSnapshot.target {
        case let .session(target):
            return target.sessionID == receipt.target.sessionID && target.projectID == receipt.target.projectID
                && target.accountID == receipt.target.accountID && target.threadID == receipt.target.threadID
                && receipt.target.engineIdentifier == (target.provider == "claude" ? "claude" : "codex")
        case let .project(project): return project == receipt.target.projectID
        case let .orchestrator(projectID): return projectID.map { $0 == receipt.target.projectID } ?? true
        }
    }

    private static func deliveryReason(_ phase: NativeInstructionReceipt.Phase) -> DependencyDiagnosticReason {
        switch phase {
        case .waiting: .waiting
        case .sending, .submitted, .unknown: .deliveryUnknown
        case .accepted, .resultSubmitted, .verified, .rejected, .failed: .observed
        }
    }

    private static func scopeID(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        // Escape the encoding marker too, so encoded IDs cannot collide with literal IDs.
        if !value.hasPrefix("b64_"), value.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
            return value
        }
        return "b64_" + Data(value.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func timestamp(_ run: ScheduledRun) -> TimeInterval {
        let value = run.updatedAt.timeIntervalSince1970
        return value.isFinite ? value : -.greatestFiniteMagnitude
    }
}
