import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import ReleaseChannelFeature

/// An external agent reads its worker's result from the receipt; the target project's lead owns
/// acceptance and integration and gets the same result once as a Cockpit message (4bafdd04, 25.10.:
/// only the external agent heard of commit 79bc66fc). One journal intent per delegation keeps a
/// retried report from reaching the lead twice; without a bound lead the coordinator takes the report
/// (`handExternalReportToCoordinator`).
enum ExternalReportLeadNotice {
    enum Outcome: Equatable {
        case sent
        case alreadySent
        case noLead
        case notDelivered(String)
    }

    /// Its own authorization check holds the notice at the lead's pause, STOP and account reserve.
    static let scope = "external-report-lead"

    /// What one attempt at the structured lead handback gave.
    enum HandbackAttempt: Equatable {
        case captured
        /// The package cannot be built for this worker (no launch, no native Goal binding, no contract).
        case unavailable
        /// A transient failure; the handback's own backoff retries it.
        case retry
    }

    /// How long a failing lead handback is retried before the notice stands in for it.
    static let handbackGrace: TimeInterval = 15 * 60

    /// Delegation and outcome already logged in this run.
    @MainActor static var logged: Set<String> = []

    static func intentID(_ delegationID: String) -> String {
        "external-report-lead:" + delegationID
    }

    /// A waiting notice follows the project's lead to another binding under an intent of its own. It
    /// grows from the one it replaces: a lead returning to an earlier thread must not meet the retired intent.
    static func intentID(following previous: String, to lead: ProjectLeadBinding) -> String {
        previous + "@" + lead.threadID
    }

    static func isIntent(_ intent: String, of delegationID: String) -> Bool {
        intent == intentID(delegationID) || intent.hasPrefix(intentID(delegationID) + "@")
    }

    /// A rejected, failed or uncertain notice is no delivery: it never settles the report, and the
    /// same intent is never sent again.
    static func counts(_ phase: NativeInstructionReceipt.Phase) -> Bool {
        ![.rejected, .failed, .unknown].contains(phase)
    }

    static func payloadIdentity(_ delegationID: String) -> String {
        "external-report-lead/v1:" + delegationID
    }

    static func text(_ report: DelegationReport, receipt: ExternalDelegationReceipt, evidence: String) -> String {
        let agent = receipt.externalAgentID.isEmpty ? "unbekannt" : receipt.externalAgentID
        let result = WorkerResultMessage.render(
            delegationID: report.delegationID, provider: receipt.provider ?? "unbekannt",
            outcome: report.outcome ?? .success, summary: report.summary, path: report.path,
            nextStep: report.nextStep,
        )
        return "[Cockpit] Externe Delegation von \(agent), zur Abnahme/Integration.\n" + result + evidence
            + "\n\nAls Projekt-Lead prüfst du Artefakt, Commit und offene Abnahmen und entscheidest über die "
            + "Integration. Das ist kein Liefer-PASS; der externe Auftraggeber liest dasselbe Ergebnis über "
            + "cockpit_delegation_status. Rückfragen an den Worker per cockpit_note."
    }

    /// `sent` answers whether the journal already holds this intent; a failed lookup sends nothing,
    /// since an earlier send may have happened. `evidence` is read only for a new message.
    @MainActor
    static func deliver<Lead>(
        _ report: DelegationReport, receipt: ExternalDelegationReceipt, lead: Lead?,
        sent: @MainActor (String) async throws -> Bool, evidence: @MainActor () async -> String,
        enqueue: @MainActor (_ intent: String, _ text: String, _ lead: Lead) async -> NativeInstructionReceipt.Phase,
        ledger: CockpitExternalReportNoticeLedger = .shared,
    ) async -> Outcome {
        guard let lead else { return .noLead }
        let intent = intentID(report.delegationID)
        do {
            // TC#398: the same content under any intent variant (moved, closed tile) counts as sent.
            if try await sent(intent) || ledger.delivered(report) {
                return .alreadySent
            }
        } catch {
            return .notDelivered("journal: \(error)")
        }
        let phase = await enqueue(intent, text(report, receipt: receipt, evidence: evidence()), lead)
        guard counts(phase) else { return .notDelivered(phase.rawValue) }
        ledger.record(report)
        return .sent
    }

    /// The lead gets exactly one acceptance request. A worker with a native Goal binding gets the
    /// structured lead handback review; this notice stands in only where that package cannot be built
    /// (e.g. a Claude worker without one, 4bafdd04), never for a transient failure. Once sent, the
    /// notice stands and no review follows; a persisted package keeps its own review retry. A delivered
    /// notice settles the report file.
    @MainActor
    static func route(
        noticeSent: @MainActor () async throws -> Bool, captureHandback: @MainActor () async -> HandbackAttempt,
        handbackPackaged: @MainActor () -> Bool, notify: @MainActor () async -> Outcome,
        acknowledge: @MainActor () -> Void,
    ) async {
        guard let sent = try? await noticeSent() else { return }
        if !sent {
            guard await captureHandback() == .unavailable, !handbackPackaged() else { return }
        }
        if await [.sent, .alreadySent].contains(notify()) {
            acknowledge()
        }
    }

    /// `stored`: the journal's own record of this Cockpit notice; `allowed` throws while the lead
    /// may not take input (pause, STOP, reserve, open question), which only defers the notice.
    @MainActor
    static func readiness<Lead>(
        _ native: NativeInstructionReceipt, stored: NativeInstructionReceipt?, lead: Lead?,
        allowed: @MainActor (Lead) throws -> Void,
    ) -> NativeInstructionReadiness {
        guard let id = native.authorizationID, native.authorizationScope == scope, isIntent(native.intentID, of: id),
              stored == native, let lead else {
            return .reject("Externer Report: Versandabsicht oder Projekt-Lead-Bindung fehlt.")
        }
        do {
            try allowed(lead)
            return .ready
        } catch let admission as CockpitExternalNoteAdmission {
            let code = switch admission {
            case let .waiting(code), let .rejected(code): code
            }
            return .wait("Externer Report wartet auf die Freigabe des Projekt-Leads (\(code)).")
        } catch {
            return .wait("Externer Report wartet auf die Freigabe des Projekt-Leads.")
        }
    }
}

extension CockpitRootView {
    func configureExternalReportLeadAuthorization() {
        relabelLegacyExternalReportAlarms(in: DelegationInbox.standard)
        configureNativeInstructionAuthorization(namespace: ExternalReportLeadNotice.scope) { native in
            let stored: NativeInstructionRecord?
            do {
                stored = try await NativeInstructionJournal.shared.lookup(native.intentID)
            } catch {
                return .wait("Externer Report wartet auf das Versandjournal.")
            }
            let lead = native.projectLead.flatMap { validProjectLeadInstruction(native) ? projectLeadSession($0) : nil }
            return ExternalReportLeadNotice.readiness(
                native, stored: stored?.senderIdentifier == SessionInputSender.cockpit.rawValue
                    ? stored?.receipt : nil, lead: lead,
            ) { try requireExternalNoteAllowed($0, allowManagedChat: true) }
        }
    }

    /// A waiting notice was never typed and its report file is already settled, so rejecting it with the
    /// old binding would lose the report (31.10.2026: three reports, when a lead returned to its source
    /// thread). It moves to the project's current lead; the caller then closes the old intent.
    func movesExternalReportNotice(_ record: NativeInstructionRecord) async -> Bool {
        guard record.receipt.authorizationScope == ExternalReportLeadNotice.scope,
              let id = record.receipt.authorizationID, let old = record.receipt.projectLead,
              let current = orchestration?.projectLead(for: old.projectID), current != old,
              let lead = projectLeadSession(current) else { return false }
        var native = await makeNativeInstructionReceipt(
            intentID: ExternalReportLeadNotice.intentID(following: record.receipt.intentID, to: current),
            payloadIdentity: ExternalReportLeadNotice.payloadIdentity(id), text: record.text, into: lead,
            authorizationID: id, authorizationScope: ExternalReportLeadNotice.scope,
        )
        native.projectLead = current
        let phase = await enqueueNativeInstruction(native, text: record.text, sender: .cockpit).phase
        return ExternalReportLeadNotice.counts(phase)
    }

    @discardableResult
    func notifyProjectLeadOfExternalReport(
        _ report: DelegationReport, receipt: ExternalDelegationReceipt,
    ) async -> ExternalReportLeadNotice.Outcome {
        let worker = receipt.sessionID.flatMap(UUID.init(uuidString:)).flatMap { id in
            workspaceSessions.first { $0.id.rawValue == id }
        }
        let binding = externalReportProject(receipt).flatMap { orchestration?.projectLead(for: $0) }
        let lead = binding.flatMap { binding in projectLeadSession(binding).map { (binding, $0) } }
        let outcome = await ExternalReportLeadNotice.deliver(
            report, receipt: receipt, lead: lead,
            sent: { try await Self.liveExternalReportLeadNotice($0) },
            evidence: {
                guard let worker else { return "" }
                return await WorkerEvidence.text(GitParallelWork.evidence(
                    in: URL(fileURLWithPath: worker.path), executor: CockpitGitWorkspace.executor,
                ))
            },
            enqueue: { intent, text, lead in
                var native = await makeNativeInstructionReceipt(
                    intentID: intent, payloadIdentity: ExternalReportLeadNotice.payloadIdentity(report.delegationID),
                    text: text, into: lead.1, authorizationID: report.delegationID,
                    authorizationScope: ExternalReportLeadNotice.scope,
                )
                native.projectLead = lead.0
                return await enqueueNativeInstruction(native, text: text, sender: .cockpit).phase
            },
        )
        Self.logExternalReportLeadNotice(report.delegationID, outcome: outcome)
        return outcome
    }

    /// The worker's project, as the lead handback resolves it; the receipt's when the tile is gone.
    func externalReportProject(_ receipt: ExternalDelegationReceipt) -> ProjectID? {
        let worker = receipt.sessionID.flatMap(UUID.init(uuidString:)).flatMap { id in
            workspaceSessions.first { $0.id.rawValue == id }
        }
        return worker?.projectID ?? receipt.projectID.flatMap(UUID.init(uuidString:)).map { ProjectID(rawValue: $0) }
    }

    static func liveExternalReportLeadNotice(_ intent: String) async throws -> Bool {
        try await NativeInstructionJournal.shared.lookup(intent).map {
            ExternalReportLeadNotice.counts($0.receipt.phase)
        } ?? false
    }

    private static func logExternalReportLeadNotice(_ id: String, outcome: ExternalReportLeadNotice.Outcome) {
        // The report is retried every cycle until acknowledged; each outcome is logged once.
        guard ExternalReportLeadNotice.logged.insert("\(id)#\(outcome)").inserted else { return }
        switch outcome {
        case .sent:
            CockpitOrchestrationLog.logger.notice("external delegation \(id, privacy: .public) report sent to lead")
        case .alreadySent:
            break
        case .noLead:
            CockpitOrchestrationLog.logger.notice(
                "external delegation \(id, privacy: .public) report: no bound project lead, not sent",
            )
        case let .notDelivered(reason):
            CockpitOrchestrationLog.logger.error(
                "external delegation \(id, privacy: .public) lead notice held: \(reason, privacy: .public)",
            )
        }
    }
}
