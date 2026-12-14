import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// The Cockpit's own proofs before a lead decision is booked.
///
/// TC#400: an `accepted` after a `changesRequested` needs the Git proof that the revision is integrated.
/// TC#344 point 3: a lead's `Live: https://… enthält <Text>` line is run by the Cockpit itself before an `accepted`
/// is booked (`LiveAssertionCheck`); only its own passing read counts, and the line then carries the Cockpit's
/// result with time and HTTP status. A failing read refuses the decision, nothing is booked. A page behind access
/// protection keeps the lead's line and is marked as not readable by the Cockpit (the credential source is a
/// lead/user decision). Free-text `Live:` lines keep the judgement of `LiveEndState`.
extension CockpitRootView {
    static let maxLiveChecks = 3

    /// Nil when recorded or already recorded with the same outcome; otherwise why not.
    func executeLeadDecision(_ checked: InboxLeadDecision, caller: String) async -> String? {
        // TC#344 point 3: executable live lines are read by the Cockpit itself before anything is booked.
        let (input, liveRefusal) = await Self.liveChecked(checked)
        if let liveRefusal {
            return liveRefusal
        }
        return await executeCheckedLeadDecision(input, caller: caller)
    }

    /// The lead-side check of a tool decision with the Cockpit's integration proof where it is needed (TC#400).
    static func decided(
        _ input: InboxLeadDecision, receipt: LeadHandbackReceipt, caller: UUID, lead: ProjectLeadBinding,
    ) async throws -> LeadHandbackDecision? {
        try await receipt.leadDecision(
            input, caller: SessionID(rawValue: caller), currentLead: lead,
            integration: correctionIntegration(input, receipt: receipt),
        )
    }

    /// The decision with its live lines annotated, or the refusal.
    static func liveChecked(
        _ input: InboxLeadDecision, now: Date = Date(),
        run: (LiveEndState.Assertion) async -> LiveAssertionCheck.Result = { await LiveAssertionCheck.run($0) },
    ) async -> (decision: InboxLeadDecision, refusal: String?) {
        guard input.outcome == .accepted else { return (input, nil) }
        let (evidence, refusal) = await liveRun(input.evidence, now: now, run: run)
        if let refusal {
            return (input, refusal)
        }
        guard evidence != input.evidence else { return (input, nil) }
        let made = try? InboxLeadDecision(
            delegationID: input.delegationID, workPackageID: input.workPackageID, sourceRevision: input.sourceRevision,
            outcome: input.outcome, reason: input.reason, nextAction: input.nextAction, evidence: evidence,
            checkedCriteria: input.checkedCriteria, deliveryEvidence: input.deliveryEvidence,
            deliveryNotApplicable: input.deliveryNotApplicable, boardIssue: input.boardIssue,
            completesTicket: input.completesTicket,
        )
        return (made ?? input, nil)
    }

    /// A native handback's `accepted` (review or later decision): the stored conflict is rechecked against a
    /// moved target, then the same live reads as the tool path; nil when the decision may stand. A native
    /// decision is not rewritten, so a passing read is not stamped into its lines.
    static func nativeAcceptanceRefusal(
        _ decision: LeadHandbackDecision, receipt: LeadHandbackReceipt, conflict: Bool,
    ) async -> String? {
        guard decision.outcome == .accepted else { return nil }
        let receipt = await refreshedLeadHandbackPrecheck(receipt)
        if conflict, let block = IntegrationPrecheck.acceptanceBlock(decision, for: receipt) {
            return block
        }
        return await liveRun(decision.evidence).refusal
    }

    /// Runs every executable live line (at most `maxLiveChecks`, more are refused rather than left unread).
    static func liveRun(
        _ lines: [String], now: Date = Date(),
        run: (LiveEndState.Assertion) async -> LiveAssertionCheck.Result = { await LiveAssertionCheck.run($0) },
    ) async -> (evidence: [String], refusal: String?) {
        var evidence = lines
        let executable = lines.indices.filter { LiveEndState.assertion(lines[$0]) != nil }
        guard executable.count <= maxLiveChecks else {
            return (
                lines,
                "Live-Prüfung des Cockpits: \(executable.count) ausführbare Live-Zeilen, höchstens "
                    + "\(maxLiveChecks) je Entscheidung. Nichts verbucht; Zeilen zusammenfassen und mit neuer "
                    + "request_id erneut entscheiden.",
            )
        }
        for index in executable {
            let line = evidence[index]
            guard let assertion = LiveEndState.assertion(line) else { continue }
            let stamp = now.formatted(.iso8601)
            switch await run(assertion) {
            case let .passed(status):
                evidence[index] = annotated(line, "vom Cockpit geprüft \(stamp) (HTTP \(status))")
            case let .protected(status):
                let note = "vom Cockpit nicht lesbar \(stamp) (HTTP \(status), Zugangsschutz)"
                evidence[index] = annotated(line, note)
            case let .failed(why):
                return (
                    lines,
                    "Live-Prüfung des Cockpits: \(assertion.url.absoluteString) enthält "
                        + "„\(assertion.text)“ nicht bestätigt (\(why)). Nichts verbucht; Live-Zustand herstellen "
                        + "und mit neuer request_id erneut entscheiden.",
                )
            }
        }
        return (evidence, nil)
    }

    /// TC#400: only an `accepted` after a `changesRequested` needs the Cockpit's ancestor proof; it is read in
    /// the lead's project folder first, then in the worker's checkout (often removed after integration).
    static func correctionIntegration(
        _ input: InboxLeadDecision, receipt: LeadHandbackReceipt,
    ) async -> IntegratedRevision.Check? {
        guard input.outcome == .accepted, receipt.decision?.outcome == .changesRequested else { return nil }
        let folders = [receipt.lead.workingDirectory, receipt.origin.workingDirectory].map {
            URL(fileURLWithPath: $0)
        }
        return await IntegratedRevision.check(
            receipt.sourceRevision,
            in: folders,
            executor: CockpitGitWorkspace.executor,
        )
    }

    /// The line plus the Cockpit's result, within the 2000-byte evidence limit.
    static func annotated(_ line: String, _ result: String) -> String {
        let suffix = " → " + result
        var head = line
        while (head + suffix).utf8.count > 2000, !head.isEmpty {
            head.removeLast()
        }
        return head + suffix
    }
}
