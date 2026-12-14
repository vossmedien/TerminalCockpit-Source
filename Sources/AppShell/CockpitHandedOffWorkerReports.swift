import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import Foundation

/// Transfers in flight and the last logged reason per report, so a cycle neither repeats an attempt
/// nor floods the log with an unchanged reason.
@MainActor
enum CockpitHandedOffWorkerReportMemory {
    static var transferring = Set<String>()
    static var lastReason: [String: String] = [:]
    static let processRebindWait = "Reportzustellung: Der Lead läuft in einer neuen Prozessgeneration; "
        + "der Report wird an sie neu gebunden."
}

extension CockpitRootView {
    /// A waiting worker report addressed to a conversation its parent tile no longer shows. It can never
    /// be typed there, so it must not hold the tile's queue; a proven handoff moves it on instead.
    func isStaleWorkerReport(_ entry: CockpitQueuedInput, session: WorkspaceSession?) -> Bool {
        guard let session, let intentID = entry.nativeIntentID,
              let record = NativeInstructionJournal.shared.records[intentID],
              record.receipt.authorizationScope == "worker-report", record.receipt.phase == .waiting else {
            return false
        }
        return !Self.matchesNativeSession(record.receipt, actual: session)
    }

    /// Runs with every queue pass; each stale report is attempted once at a time. A report to the tile's
    /// current conversation whose process was restarted moves to the new process generation (TC#148).
    func transferHandedOffWorkerReports() {
        for record in NativeInstructionJournal.shared.waitingRecords()
            where record.receipt.authorizationScope == "worker-report" {
            let intentID = record.receipt.intentID
            guard let parent = workspaceSessions.first(where: { $0.id == record.receipt.target.sessionID }),
                  runtimeStore.runtime(for: parent.id)?.lifecycle.isRunning == true,
                  CockpitHandedOffWorkerReportMemory.transferring.insert(intentID).inserted else { continue }
            let handedOff = !Self.matchesNativeSession(record.receipt, actual: parent)
            guard handedOff || Self.mayAwaitProcessRebind(record.receipt) else {
                CockpitHandedOffWorkerReportMemory.transferring.remove(intentID)
                continue
            }
            Task {
                defer { CockpitHandedOffWorkerReportMemory.transferring.remove(intentID) }
                let reason = handedOff ? await transferHandedOffWorkerReport(record, parent: parent)
                    : await rebindWorkerReportToCurrentProcess(record, parent: parent)
                guard let reason, CockpitHandedOffWorkerReportMemory.lastReason[intentID] != reason else { return }
                CockpitHandedOffWorkerReportMemory.lastReason[intentID] = reason
                let tile = parent.id.rawValue.uuidString
                CockpitOrchestrationLog.logger.notice(
                    "handoff \(intentID, privacy: .public) \(tile, privacy: .public): \(reason, privacy: .public)",
                )
                CockpitInboxStuckReports.notice(report: intentID, reason: reason, source: InboxSource(
                    label: parent.project + " · " + parent.session, projectID: parent.projectID, sessionID: parent.id,
                ))
            }
        }
    }

    /// A handed-off parent keeps its tile but not its conversation, so a waiting report still names the
    /// conversation it left, which never receives it. Exactly once it moves to the tile's current
    /// conversation: the new intent derives from the old one, and the old closes only after the new is
    /// durable. Returns the outcome or the concrete reason it stays waiting (diagnostic only).
    private func transferHandedOffWorkerReport(_ record: NativeInstructionRecord, parent: WorkspaceSession) async
        -> String {
        let receipt = record.receipt
        let checked = await handedOffWorkerReportAuthority(record, parent: parent)
        guard case let .success((authority, current)) = checked, let authorization = receipt.authorizationID else {
            if case let .failure(wait) = checked {
                return wait.reason
            }
            return "waits: authorization missing"
        }
        return await moveWorkerReport(
            record, authority: authority, authorization: authorization, into: current,
            intentID: receipt.intentID + "@handed-off",
            detail: String(localized: "An die aktuelle Unterhaltung der Parent-Kachel übergeben.", bundle: .main),
            outcome: "transferred to the tile's current conversation",
        )
    }

    /// Same tile and conversation, a new process: the unsent report moves to the current process generation
    /// exactly as a handoff does. nil while there is nothing to rebind (no log line).
    private func rebindWorkerReportToCurrentProcess(_ record: NativeInstructionRecord, parent: WorkspaceSession) async
        -> String? {
        let receipt = record.receipt
        let copyID = receipt.intentID + "@rebound"
        let detail = String(localized: "An die neue Prozessgeneration des Leads neu gebunden.", bundle: .main)
        // One copy per original, whatever generation it went to: a durable copy carries the report, so only
        // the original still closes (an earlier close failed); a different copy blocks any second one.
        if let copy = try? await NativeInstructionJournal.shared.lookup(copyID) {
            guard copy.text == record.text, copy.receipt.authorizationID == receipt.authorizationID,
                  copy.receipt.workerReportAuthority == receipt.workerReportAuthority else {
                return "waits: a different rebound copy exists"
            }
            return await closeMovedWorkerReport(
                receipt, in: parent.id, detail: detail, outcome: "original closed; its rebound copy exists",
            )
        }
        let actual = await nativeInstructionTarget(parent)
        guard Self.reportAwaitsProcessRebind(receipt, session: parent, actual: actual),
              let revision = actual.runtimeRevision, let authorization = receipt.authorizationID else { return nil }
        guard let authority = try? workerReportAuthority(for: record, logging: false) else {
            return "waits: report authority for the current process not confirmed"
        }
        return await moveWorkerReport(
            record, authority: authority, authorization: authorization, into: parent,
            intentID: copyID, detail: detail,
            outcome: "rebound to the lead's current process", expectedRevision: revision,
        )
    }

    /// Cheap pre-check before any process capture: only an unsent report with a recorded generation.
    static func mayAwaitProcessRebind(_ receipt: NativeInstructionReceipt) -> Bool {
        receipt.phase == .waiting && receipt.sendingAt == nil && receipt.baselineTurnIDs == nil
            && receipt.nativeTurnID == nil && receipt.dispatchRuntimeRevision != nil
    }

    /// A changed send target rejects the input; an unsent report to the same lead conversation in a new
    /// process waits for `rebindWorkerReportToCurrentProcess` instead and is never lost (TC#148).
    static func changedTargetReadiness(
        _ receipt: NativeInstructionReceipt, session: WorkspaceSession, actual: NativeInstructionTarget, began: Bool,
    ) -> NativeInstructionReadiness {
        if !began, reportAwaitsProcessRebind(receipt, session: session, actual: actual) {
            return .wait(CockpitHandedOffWorkerReportMemory.processRebindWait)
        }
        return .reject("Account, Thread oder native Prozessgeneration des Versandziels hat sich geändert.")
    }

    /// An unsent worker report whose tile, project, account and conversation still hold and only the
    /// native process generation changed: a restart of the lead's CLI, never another recipient.
    static func reportAwaitsProcessRebind(
        _ receipt: NativeInstructionReceipt, session: WorkspaceSession, actual: NativeInstructionTarget,
    ) -> Bool {
        receipt.authorizationScope == "worker-report" && receipt.phase == .waiting && receipt.sendingAt == nil
            && receipt.baselineTurnIDs == nil && receipt.nativeTurnID == nil
            && matchesNativeSession(receipt, actual: session)
            && actual.sessionID == receipt.target.sessionID && actual.projectID == receipt.target.projectID
            && actual.accountID == receipt.target.accountID
            && actual.engineIdentifier == receipt.target.engineIdentifier
            && actual.runtimeRevision != nil && receipt.dispatchRuntimeRevision != nil
            && actual.runtimeRevision != receipt.dispatchRuntimeRevision
    }

    /// The new intent derives from the old one, and the old closes only after the new is durable.
    private func moveWorkerReport(
        _ record: NativeInstructionRecord, authority: CockpitSessionNoteAuthority, authorization: String,
        into current: WorkspaceSession, intentID: String, detail: String, outcome: String,
        expectedRevision: String? = nil,
    ) async -> String {
        let receipt = record.receipt
        guard var moved = try? await makeNativeInstructionReceipt(
            intentID: intentID, payloadIdentity: Self.workerReportPayloadIdentity(
                intentID: intentID, authorization: authorization, authority: authority,
            ), text: record.text, into: current, authorizationID: authorization, authorizationScope: "worker-report",
        ) else { return "waits: payload identity unavailable" }
        // The process may have changed again during the capture; a copy for no current process never helps.
        // The tile may also have changed account or conversation meanwhile: the copy keeps the original's.
        if let expectedRevision {
            guard moved.dispatchRuntimeRevision == expectedRevision else {
                return "waits: the lead's process changed again"
            }
            guard let latest = workspaceSessions.first(where: { $0.id == current.id }),
                  Self.matchesNativeSession(receipt, actual: latest),
                  moved.target.accountID == receipt.target.accountID,
                  moved.target.projectID == receipt.target.projectID else {
                return "waits: the lead's binding changed during the rebind"
            }
        }
        moved.workerReportAuthority = receipt.workerReportAuthority
        _ = await enqueueNativeInstruction(moved, text: record.text, sender: .cockpit)
        guard let confirmed = try? await NativeInstructionJournal.shared.lookup(intentID),
              confirmed.text == record.text,
              confirmed.receipt.payloadDigest == moved.payloadDigest,
              confirmed.receipt.authorizationID == authorization,
              confirmed.receipt.workerReportAuthority == receipt.workerReportAuthority,
              confirmed.receipt.target.sessionID == current.id else {
            return "waits: current conversation not ready for a durable transfer"
        }
        return await closeMovedWorkerReport(
            receipt,
            in: current.id,
            detail: detail,
            outcome: "\(outcome) as \(intentID)",
        )
    }

    /// The original closes only once its copy is durable; its queued entry leaves the tile's queue.
    private func closeMovedWorkerReport(
        _ receipt: NativeInstructionReceipt, in tile: SessionID, detail: String, outcome: String,
    ) async -> String {
        do {
            try await NativeInstructionJournal.shared.transition(
                receipt.intentID, to: .rejected, detail: detail, expectedReceipt: receipt,
            )
        } catch { return "waits: transferred copy durable, original not yet closed" }
        if let entry = CockpitWorkerLinks.shared.queuedInputs[tile]?.first(where: {
            $0.nativeIntentID == receipt.intentID
        }) {
            CockpitWorkerLinks.shared.acknowledgeInput(entry, for: tile)
        }
        return outcome
    }

    private struct TransferWait: Error {
        let reason: String
    }

    /// The report's captured parent is this tile before a recorded handoff, and everything else still holds.
    private func handedOffWorkerReportAuthority(
        _ record: NativeInstructionRecord, parent: WorkspaceSession,
    ) async -> Result<(CockpitSessionNoteAuthority, WorkspaceSession), TransferWait> {
        let receipt = record.receipt
        guard let handoff = try? Self.workerReportHandoff(receipt.authorizationID),
              let launch = try? await NativeInstructionJournal.shared.lookup(handoff) else {
            return .failure(.init(reason: "waits: launch receipt not found"))
        }
        guard let original = receipt.workerReportAuthority.flatMap({ Data(base64Encoded: $0) })
            .flatMap({ try? JSONDecoder().decode(CockpitSessionNoteAuthority.self, from: $0) }) else {
            return .failure(.init(reason: "waits: captured authority unreadable"))
        }
        let left = original.source
        guard left.sessionID == parent.id, left.projectID == receipt.target.projectID,
              left.accountID == receipt.target.accountID,
              left.threadID == (receipt.target.threadID ?? receipt.observedThreadID) else {
            return .failure(.init(reason: CockpitInboxStuckReports.addressedElsewhere))
        }
        guard let current = workspaceSessions.first(where: { $0.id == parent.id }),
              Self.isHandedOffParent(left, current: current) else {
            return .failure(.init(reason: "waits: the tile's earlier account/thread is not a recorded handoff"))
        }
        guard NativeInstructionJournal.shared.records[handoff]?.receipt == launch.receipt,
              let authority = try? verifiedWorkerReportAuthority(record, logging: false) else {
            return .failure(.init(reason: "waits: worker link, contract, launch or body differs from the capture"))
        }
        return .success((authority, current))
    }

    /// Resolves the active journal record for a report intent, preferring `@handed-off` and `@rebound` copies.
    static func activeReportRecord(
        for intentID: String, in journal: NativeInstructionJournal,
    ) async throws -> NativeInstructionRecord? {
        for candidate in [intentID + "@handed-off", intentID + "@rebound", intentID] {
            if let record = try await journal.lookup(candidate) {
                return record
            }
        }
        return nil
    }

    /// Confirms text-only report delivery only once the recipient receipt accepted it; in-flight phases wait.
    func confirmTextOnlyReportDelivery(
        _ pending: PendingDelegationReport, record: NativeInstructionRecord,
        error: LeadHandbackOriginUnavailable, gate: (key: LeadHandbackRetryBackoff.Key, fingerprint: String)?,
    ) -> Bool {
        guard [.accepted, .resultSubmitted, .verified].contains(record.receipt.phase) else {
            if record.receipt.phase == .waiting {
                CockpitWorkerLinks.shared.queueNativeInstruction(record)
                noteWorkerReportWait(pending, reason: "Berichtszustellung an den Lead wartet auf Bestätigung")
                return false
            }
            noteHeldLeadHandback(record, error: error, gate: gate)
            noteWorkerReportWait(pending, reason: "Übergabe an den Lead noch unbestätigt")
            return false
        }
        CockpitOrchestrationLog.logger.notice(
            "worker report \(pending.id, privacy: .public) delivered as text: no native worker Goal binding",
        )
        return true
    }
}
