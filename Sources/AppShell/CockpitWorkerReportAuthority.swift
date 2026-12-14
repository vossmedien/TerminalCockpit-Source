import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    static func workerReportAuthorization(_ pending: PendingDelegationReport, handoff: String) throws -> String {
        let digest = nativeInstructionPayloadDigest(
            payloadIdentity: "worker-report-file/v1", text: pending.data.base64EncodedString(),
        )
        return try JSONEncoder().encode([handoff, digest]).base64EncodedString()
    }

    static func workerReportHandoff(_ authorization: String?, logging: Bool = true) throws -> String {
        guard let authorization, let bytes = Data(base64Encoded: authorization),
              let fields = try? JSONDecoder().decode([String].self, from: bytes), fields.count == 2,
              fields[0].hasPrefix("worker-handoff:"), fields[1].count == 64 else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line, logging: logging)
        }
        return fields[0]
    }

    func workerReportAuthority(
        handoff: String, launch durableLaunch: NativeInstructionReceipt? = nil, logging: Bool = true,
    ) throws -> CockpitSessionNoteAuthority {
        guard let launch = durableLaunch ?? NativeInstructionJournal.shared.records[handoff]?.receipt,
              launch.intentID == handoff,
              let child = windowRegistry.session(for: launch.target.sessionID),
              let link = CockpitWorkerLinks.shared.links[child.id], link.handoff?.intentID == handoff,
              let parent = windowRegistry.session(for: link.parent) else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line, logging: logging)
        }
        return try .init(
            source: parent, target: child, link: link, receipt: launch,
            showedEarlier: { Self.tileShowed(parent.id, accountID: $0, threadID: $1) },
        )
    }

    /// The authority with the launch as the journal stores it, and that launch. The projection keeps only
    /// the newest settled receipts: a launch older than those is not in `records`, and reading it only
    /// from there sent five restored reports straight back to quarantine (Kandidat 2003, TC#148).
    func durableWorkerReportAuthority(
        handoff: String, logging: Bool = true,
    ) async throws -> (authority: CockpitSessionNoteAuthority, launch: NativeInstructionReceipt?) {
        let launch = try await NativeInstructionJournal.shared.lookup(handoff)?.receipt
        return try (workerReportAuthority(handoff: handoff, launch: launch, logging: logging), launch)
    }

    /// The parent tile handed its conversation to another provider or account: same tile, project
    /// and folder, and the account/thread pair it left is recorded for exactly this tile.
    static func isHandedOffParent(
        _ old: SessionGoalBinding, current: WorkspaceSession, defaults: UserDefaults = .cockpit,
    ) -> Bool {
        guard old.sessionID == current.id, old.projectID == current.projectID, old.path == current.path,
              let thread = old.threadID, !old.matches(current) else { return false }
        return tileShowed(current.id, accountID: old.accountID, threadID: thread, defaults: defaults)
    }

    /// The tile earlier showed exactly this account/thread pair, recorded by a provider handoff
    /// (`CockpitProviderOrigins`) or any replacement on the same tile (`CockpitTilePredecessors`).
    static func tileShowed(
        _ tile: SessionID, accountID: AccountID, threadID: String, defaults: UserDefaults = .cockpit,
    ) -> Bool {
        let origin = CockpitProviderOrigins.origin(for: tile, defaults: defaults)
        if origin?.accountID == accountID, origin?.threadID == threadID {
            return true
        }
        return CockpitTilePredecessors.showed(tile, accountID: accountID, threadID: threadID, defaults: defaults)
    }

    static func workerReportPayloadIdentity(
        intentID: String, authorization: String, authority: CockpitSessionNoteAuthority,
    ) throws -> String {
        try JSONEncoder().encode(["worker-report/v1", intentID, authorization, authority.identity()])
            .base64EncodedString()
    }

    /// Original history and the whole parent/child contract survive after the file is acknowledged.
    func workerReportAuthority(
        for record: NativeInstructionRecord, launch: NativeInstructionReceipt? = nil, logging: Bool = true,
    ) throws -> CockpitSessionNoteAuthority {
        let authority = try verifiedWorkerReportAuthority(record, launch: launch, logging: logging)
        guard let parent = windowRegistry.session(for: authority.source.sessionID),
              Self.matchesNativeSession(record.receipt, actual: parent) else {
            throw NativeInstructionJournal.conflict(
                at: #fileID, line: #line, intent: record.receipt.intentID, logging: logging,
            )
        }
        return authority
    }

    /// The record's own contract, sender and body, independent of the conversation it is addressed to.
    func verifiedWorkerReportAuthority(
        _ record: NativeInstructionRecord, launch: NativeInstructionReceipt? = nil, logging: Bool = true,
    ) throws -> CockpitSessionNoteAuthority {
        let receipt = record.receipt
        let handoff = try Self.workerReportHandoff(receipt.authorizationID, logging: logging)
        let authority = try capturedWorkerReportAuthority(
            receipt, handoff: handoff, launch: launch, logging: logging,
        )
        guard receipt.authorizationScope == "worker-report", receipt.intentID.hasPrefix("worker-report:report-"),
              record.senderIdentifier == SessionInputSender.cockpit.rawValue,
              let authorization = receipt.authorizationID,
              try Self.nativeInstructionPayloadDigest(
                  payloadIdentity: Self.workerReportPayloadIdentity(
                      intentID: receipt.intentID, authorization: authorization, authority: authority,
                  ), text: record.text,
              ) == receipt.payloadDigest else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line, logging: logging)
        }
        return authority
    }

    private func capturedWorkerReportAuthority(
        _ receipt: NativeInstructionReceipt, handoff: String, launch durableLaunch: NativeInstructionReceipt? = nil,
        logging: Bool = true,
    ) throws -> CockpitSessionNoteAuthority {
        guard let context = receipt.workerReportAuthority, let captured = Data(base64Encoded: context),
              let original = try? JSONDecoder().decode(CockpitSessionNoteAuthority.self, from: captured),
              let parent = windowRegistry.session(for: original.source.sessionID),
              // A handed-off parent keeps its tile; history account and model belong to the new conversation.
              // The model is no binding of the same conversation either (`sameReportAssignment`, TC#148).
              (original.source.matches(parent) && parent.effectiveHistoryAccountID == original.sourceHistory)
              || Self.isHandedOffParent(original.source, current: parent),
              parent.permissions == original.sourcePermissions, parent.memory == original.sourceMemory,
              let link = CockpitWorkerLinks.shared.links[original.target.sessionID],
              link.parent == parent.id, link.delegationID == original.delegationID,
              link.contract == original.contract, link.startedAt == original.startedAt,
              link.handoff == original.handoff,
              link.worksIn(original.launchPlan.workingDirectory, launchedAt: original.launchPlan),
              link.branch == original.launchPlan.branch,
              link.provider == original.launchPlan.providerIdentifier,
              let launch = durableLaunch ?? NativeInstructionJournal.shared.records[handoff]?.receipt,
              launch.intentID == handoff,
              original.handoff.intentID == handoff, "worker-handoff:" + original.delegationID == handoff,
              launch.receiptID == original.launchReceiptID, launch.launchPlan == original.launchPlan,
              launch.launchState == .bound, launch.nativeTurnID == original.launchTurnID,
              launch.target.sessionID == original.target.sessionID,
              link.projectID == launch.target.projectID,
              Self.continuesLaunch(
                  tile: original.target.sessionID, historyAccountID: original.targetHistory,
                  threadID: original.target.threadID, launch: launch,
              ),
              [.accepted, .resultSubmitted, .verified].contains(launch.phase) else {
            throw NativeInstructionJournal.conflict(
                at: #fileID, line: #line, intent: receipt.intentID, logging: logging,
            )
        }
        try CockpitSessionProjectMoveRouting.requireCaptured(original, launch: launch)
        // A closed child need not be resurrected to deliver its already claimed informational result.
        if windowRegistry.containsSession(original.target.sessionID) {
            let current = try workerReportAuthority(handoff: handoff, launch: launch, logging: logging)
            guard current == original || (current.sameReportAssignment(as: original)
                && (current.source == original.source || Self.isHandedOffParent(original.source, current: parent)))
            else {
                throw SessionInputNotWanted()
            }
        }
        return original
    }

    func authorizeWorkerReport(_ receipt: NativeInstructionReceipt) async -> NativeInstructionReadiness {
        if let held = CockpitReportDeliveryOutcome.hold(receipt) { // refusal backoff (#149)
            return held
        }
        do {
            let journal = NativeInstructionJournal.shared
            let handoff = try Self.workerReportHandoff(receipt.authorizationID)
            guard let launch = try await journal.lookup(handoff)?.receipt,
                  let record = try await journal.lookup(receipt.intentID), record.receipt == receipt else {
                return .wait("Der ursprüngliche Reportvertrag ist noch nicht verfügbar.")
            }
            try await CockpitSessionProjectMoveControl.loadProjection()
            _ = try workerReportAuthority(for: record, launch: launch, logging: false)
            try requireWorkerReportExecution(receipt, logging: false)
            return .ready
        } catch let admission as CockpitExternalNoteAdmission {
            CockpitNativeDeliveryDiagnostic.record(
                .reportAuthorizationCatch,
                error: admission,
                receiptID: receipt.receiptID,
            )
            // The parent is right but not free (e.g. NOTE_WAITING_FOR_USER); the code names why.
            let code = switch admission {
            case let .waiting(code), let .rejected(code): code
            }
            return .wait("Reportzustellung wartet auf die Freigabe des Parents (\(code)).")
        } catch {
            CockpitNativeDeliveryDiagnostic.record(
                .reportAuthorizationCatch,
                error: error,
                receiptID: receipt.receiptID,
            )
            return CockpitReportDeliveryOutcome.readiness(after: error, receiptID: receipt.receiptID) // #149
        }
    }

    /// Synchronous fence immediately before every effect; unknown never becomes a new dispatch.
    /// A readiness probe asks quietly and names its reason in the row; the effect keeps its line.
    func requireWorkerReportExecution(_ receipt: NativeInstructionReceipt, logging: Bool = true) throws {
        guard receipt.authorizationScope == "worker-report" else { return }
        guard let record = NativeInstructionJournal.shared.records[receipt.intentID], record.receipt == receipt else {
            throw SessionInputNotWanted()
        }
        let authority = try workerReportAuthority(for: record, logging: logging)
        guard let parent = windowRegistry.session(for: authority.source.sessionID) else {
            throw SessionInputNotWanted()
        }
        _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try requireExternalNoteAllowed(parent)
    }
}
