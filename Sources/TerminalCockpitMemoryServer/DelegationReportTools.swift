import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import ReleaseChannelFeature
import SessionInsightFeature

extension DelegationMCPServer {
    /// Entry point for the existing cockpit_report dispatcher; only the delegation's bound worker may report.
    func durableWorkerReport(_ arguments: [String: Any]) throws -> String {
        // The boundary normalization: every delegation ID is lowercase here and exact afterwards, so a
        // caller's other casing can neither miss nor overwrite an existing receipt or report file.
        let delegation = try requiredMessageText(arguments, "delegation_id").lowercased()
        guard ExternalDelegationReceipt.isValidID(delegation),
              let outcome = try DelegationOutcome(reported: requiredMessageText(arguments, "status")) else {
            throw DelegationToolError.invalid("delegation_id/status")
        }
        let ticketResults = try Self.parseWaveTicketResults(arguments["ticket_results"])
        let report = try DelegationReport(
            delegationID: delegation, summary: requiredMessageText(arguments, "summary"), outcome: outcome,
            path: requiredMessageText(arguments, "path"), nextStep: requiredMessageText(arguments, "next_step"),
            hints: (arguments["hints"] as? [Any])?.compactMap { ($0 as? String)?.trimmed }.filter { !$0.isEmpty },
            ticketResults: ticketResults, completesTicket: arguments["completes_ticket"] as? Bool,
        )
        let submission = try DelegationReportTools.submitOnce(report, from: sessionID, in: inbox)
        return DelegationReportTools.receiptText(submission, delegation: delegation)
    }
}

/// The original report file plus existing delegation receipt are the durable once-only boundary.
/// No separate handback store; the consumer writes the receipt before acknowledging the file.
enum DelegationReportTools {
    enum Submission: Equatable {
        /// First durable report for this delegation.
        case recorded
        /// The same content was already taken; nothing changes.
        case duplicate
        /// Newer content replaced the earlier report before the app bound itself to it.
        case replaced
        /// The app already bound the earlier version; the newer content is not a second report.
        case earlierVersionBound
        /// TC#253: the lead asked for changes on the bound report; this is the report of that correction round.
        case correctionRound(Int)
    }

    /// A report from any other session than the delegation's worker is refused before anything is written.
    enum SenderError: LocalizedError, Equatable {
        case unbound(String)
        /// The refusal names the bound worker and the caller. Both are diagnostic only: `worker` stays `nil`
        /// when nothing names a worker, and the detail never changes the refusal itself (`==`).
        case foreign(String, worker: String?, caller: String?)
        /// The app runs, but its published session list is too old to prove the worker link.
        case aging(String, TimeInterval)
        /// The delegation cannot take a result in this state any more.
        case settled(String, ExternalDelegationReceipt.State)

        /// The refusal without diagnostic detail, for callers that only need the delegation.
        static func foreign(_ delegation: String) -> SenderError {
            .foreign(delegation, worker: nil, caller: nil)
        }

        /// The two sessions of a refused report are one refusal for that delegation, so equality compares the
        /// delegation only. Otherwise the same refusal would differ by caller, which no caller can know.
        static func == (lhs: SenderError, rhs: SenderError) -> Bool {
            switch (lhs, rhs) {
            case let (.unbound(left), .unbound(right)): left == right
            case let (.foreign(left, _, _), .foreign(right, _, _)): left == right
            case let (.aging(left, leftAge), .aging(right, rightAge)): left == right && leftAge == rightAge
            case let (.settled(left, leftState), .settled(right, rightState)):
                left == right && leftState == rightState
            default: false
            }
        }

        /// Six characters, as the cockpit labels a session, so a cross-binding shows at once.
        private static func shortID(_ session: String?) -> String {
            guard let session, !session.isEmpty else { return "nicht belegt" }
            return String(session.prefix(6)).uppercased()
        }

        var errorDescription: String? {
            switch self {
            case let .unbound(id):
                "SENDER_UNBOUND: Rückgabe für \(id) abgewiesen; diese Session hat keine Cockpit-Sessionbindung. "
                    + "Nichts geschrieben."
            case let .foreign(id, worker, caller):
                "SENDER_FOREIGN: Rückgabe für \(id) abgewiesen; diese Session ist nicht der gebundene Worker "
                    + "dieser Delegation. Gebundener Worker \(Self.shortID(worker)), "
                    + "Aufrufer \(Self.shortID(caller)). Nichts geschrieben."
            case let .aging(id, age):
                "SOURCE_AGING: Die Cockpit-App läuft, hat ihre Sessionliste aber seit \(Int(age)) s nicht "
                    + "erneuert; die Worker-Bindung für \(id) ist gerade nicht belegbar. Nichts geschrieben. "
                    + "Wiederhole denselben Report nach etwa 60 s unverändert."
            case let .settled(id, state):
                "DELEGATION_SETTLED: Die Delegation \(id) steht auf „\(state.rawValue)“; eine Rückgabe ist "
                    + "dort nicht mehr vorgesehen, nichts geschrieben. Neue Belege einmal über cockpit_note an "
                    + "den Lead geben und nicht erneut melden."
            }
        }
    }

    /// What proves the caller is the delegation's worker; also what a report may rely on.
    enum Binding: Equatable {
        /// The durable delegation names this session (ADR 0045, rule 1). Independent of the app.
        case receipt(ExternalDelegationReceipt)
        /// The app's published worker link names this session (ADR 0045, rule 2). `appGone`: the app that
        /// wrote the list already exited (restart); it revalidates the link before delivering.
        case workerLink(delegationID: String, appGone: Bool)

        /// The app's own spelling of the delegation; every file name derives from it, never from the
        /// caller's casing.
        var delegationID: String {
            switch self {
            case let .receipt(receipt): receipt.id
            case let .workerLink(delegationID, _): delegationID
            }
        }
    }

    static func submitOnce(
        _ report: DelegationReport, from sender: String?, in inbox: DelegationInbox,
    ) throws -> Submission {
        guard ExternalDelegationReceipt.isValidID(report.delegationID) else {
            throw DelegationToolError.invalid("delegation_id")
        }
        let binding = try requireBoundWorker(sender, delegation: report.delegationID, in: inbox)
        return try inbox.withReportWriterLock { try persistFirst(report, in: inbox, boundBy: binding) }
    }

    /// The sender is the helper's own session (its launch environment), never an argument. Provider
    /// handoffs and account switches keep the tile ID the receipt names; a worker the app started
    /// again in a new tile is known only by the app's worker link in a current snapshot.
    static func requireBoundWorker(
        _ sender: String?, delegation: String, in inbox: DelegationInbox,
    ) throws -> Binding {
        guard let sender = sender?.trimmed.lowercased(), !sender.isEmpty else {
            throw SenderError.unbound(delegation)
        }
        let receipt = inbox.externalReceipt(id: delegation)
        if let receipt, receipt.sessionID?.lowercased() == sender {
            return .receipt(receipt)
        }
        let snapshot = SessionInsightStore(inbox: inbox).read()
        if let snapshot,
           let source = snapshot.sessions.first(where: {
               $0.id.lowercased() == sender && $0.workerDelegationID?.lowercased() == delegation.lowercased()
           }), let link = source.workerDelegationID {
            // A worker reports during its last turn, often while the app restarts behind it. The link that
            // the exited instance wrote stays the same app-side binding the new instance restores; it
            // revalidates it against the journal before delivery, so the report is retained, not lost.
            switch snapshot.freshness() {
            case .current: return .workerLink(delegationID: link, appGone: false)
            case .appGone: return .workerLink(delegationID: link, appGone: true)
            case let .aging(age): throw SenderError.aging(delegation, age)
            }
        }
        // Refused as before. The message names both sides so a worker spots a cross-binding at once.
        throw SenderError.foreign(
            delegation,
            worker: receipt?.sessionID ?? snapshot?.sessions.first {
                $0.workerDelegationID?.lowercased() == delegation.lowercased()
            }?.id,
            caller: sender,
        )
    }

    private static func persistFirst(
        _ report: DelegationReport, in inbox: DelegationInbox, boundBy binding: Binding,
    ) throws -> Submission {
        // Listing/read failures are unknown. Never infer that an earlier send did not happen.
        let names = try FileManager.default.contentsOfDirectory(atPath: inbox.directory.path)
        let id = binding.delegationID
        let canonical = report.withDelegationID(id)
        let prefix = "report-\(id)-"
        let originals = names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") }
        let receipt = names.contains("delegation-\(id).json") ? inbox.externalReceipt(id: id) : nil
        // A reopened worker's own report replaces the end report its stop wrote, once (TC#55).
        let replacesStop = receipt?.report?.isStopEndReport == true
            && !ExternalDelegationReceipt.isStopEndReport(canonical)
        // Once the app bound these bytes, they are final: no replacement and no second report, even
        // after the file was acknowledged and is gone.
        if receipt == nil, let bound = inbox.boundReport(id: id) {
            return bound.bodyDigest == DelegationReportBody.digest(canonical) ? .duplicate : .earlierVersionBound
        }
        if !originals.isEmpty {
            let pending = inbox.pendingReports().filter { originals.contains($0.id) }
            guard pending.count == originals.count else { throw OrchestratorMessageError.conflict }
            if pending.allSatisfy({ sameBody($0.report, canonical) }) {
                return .duplicate
            }
            if replacesStop, pending.allSatisfy({ ExternalDelegationReceipt.isStopEndReport($0.report) }) {
                try write(canonical, to: inbox.directory.appending(path: prefix + "handback.json"))
                return .recorded
            }
            // Still unbound by the app (its receipt holds no report, or a worker link carries none): the
            // newer content replaces it. An app that already took the earlier report keeps it.
            guard originals.count == 1, receipt.map(\.mayStillReport) ?? true, receipt?.report == nil else {
                return .earlierVersionBound
            }
            try write(canonical, to: inbox.directory.appending(path: originals[0]))
            return .replaced
        }
        if let receipt {
            if let recorded = receipt.report, !replacesStop {
                return try secondReport(canonical, recorded: recorded, receipt: receipt, in: inbox)
            }
            // Starting/unknown/declined is not a reportable artifact and must not trigger another start,
            // also not through a worker link that still names this session (ADR 0045).
            guard replacesStop || receipt.mayStillReport else { throw SenderError.settled(id, receipt.state) }
            try write(canonical, to: inbox.directory.appending(path: prefix + "handback.json"))
            return .recorded
        }
        // A delegation the app bound to its worker link keeps no external receipt: the link is its
        // durable delegation, and the report file itself is the durable handback the app consumes.
        guard case .workerLink = binding else { throw OrchestratorMessageError.unavailable }
        try write(canonical, to: inbox.directory.appending(path: prefix + "handback.json"))
        return .recorded
    }

    /// A report after the bound one: the same content, the open correction round's report (TC#253), else refused.
    private static func secondReport(
        _ report: DelegationReport, recorded: ExternalDelegationReceipt.Report,
        receipt: ExternalDelegationReceipt, in inbox: DelegationInbox,
    ) throws -> Submission {
        if matchesRecorded(report, recorded) {
            return .duplicate
        }
        guard let round = openCorrectionRound(receipt) else { return .earlierVersionBound }
        let file = "report-\(report.delegationID)-correction-\(round).json"
        try write(report, to: inbox.directory.appending(path: file))
        return .correctionRound(round)
    }

    private static func write(_ report: DelegationReport, to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(report).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// A durable acceptance is the worker's handback; delivery to a busy lead is the Cockpit's job.
    static func receiptText(_ submission: Submission, delegation: String) -> String {
        let state = switch submission {
        case .recorded: "ist dauerhaft angenommen"
        case .duplicate: "ist bereits mit genau diesem Inhalt angenommen; nichts geändert"
        case .replaced: "ersetzt den noch nicht übernommenen früheren Bericht und ist dauerhaft angenommen"
        case .earlierVersionBound:
            "ist bereits in einer früheren Fassung angenommen; dieser abweichende "
                + "Inhalt wird kein zweiter Bericht. Neue Belege einmal über cockpit_note an denselben Lead geben"
        case let .correctionRound(round):
            "ist als Bericht der Korrekturrunde \(round) dauerhaft angenommen; der Lead erhält ihn wie den "
                + "ersten Bericht und entscheidet erneut über die Abnahme"
        }
        return "Rückgabe für \(delegation) \(state). Damit gilt sie für dich als zurückgegeben: Du kannst dein "
            + "Ziel beenden. Diese Quittung belegt nur die dauerhafte Annahme, nicht die Zustellung beim Lead. "
            + "Den endgültigen Zustellzustand bestimmt der gebundene Handback-Carrier; bleibt sein Ausgang "
            + "ungeklärt, bleibt er unknown. Nicht erneut melden und den Nutzer nicht wegen der Zustellung fragen. "
            + "Abnahme/Lead zuständig: Der bestehende Empfänger prüft Artefakt und offene Abnahmen. "
            + "Diese Quittung ist kein Liefer-PASS; das Cockpit ändert dein natives Goal nicht. "
            + "Bei ungeklärtem Versand kein neues Senden; ohne neue ausführbare Arbeit keine autonomen Warteturns."
    }

    static func sameBody(_ lhs: DelegationReport, _ rhs: DelegationReport) -> Bool {
        lhs.delegationID == rhs.delegationID && lhs.summary == rhs.summary && lhs.outcome == rhs.outcome
            && lhs.path == rhs.path && lhs.nextStep == rhs.nextStep && lhs.hints == rhs.hints
            && lhs.completesTicket == rhs.completesTicket
    }

    private static func matchesRecorded(
        _ report: DelegationReport, _ recorded: ExternalDelegationReceipt.Report,
    ) -> Bool {
        recorded.outcome == (report.outcome ?? .success).rawValue && recorded.completesTicket == report.completesTicket
            && recorded.summary == ExternalDelegationReceipt.redactedSummary(report.summary)
            && recorded.path == report.path
            && recorded.nextStep == report.nextStep.map(ExternalDelegationReceipt.redactedSummary)
    }
}

extension DelegationReportTools {
    /// TC#253: the round a lead's `changesRequested` opened on a session's reported delegation, until the app
    /// takes the round's report over (`CockpitRootView.takeCorrectionReport` clears the decision). Not a Codex
    /// worker's: its correction keeps its native handback; an external agent's, a board start's or a parentless
    /// global worker's receipt has its own delivery. Each of those keeps the single report.
    static func openCorrectionRound(_ receipt: ExternalDelegationReceipt) -> Int? {
        guard receipt.externalAgentID.isEmpty, receipt.requesterSessionID != nil, !isCodexWorker(receipt),
              receipt.state == .reported, !receipt.isSuperseded,
              receipt.cost?.leadDecision == LeadHandbackDecision.Outcome.changesRequested.rawValue,
              let round = receipt.cost?.correctionRounds, round > 0 else { return nil }
        return round
    }

    /// The requested provider, or under automatic routing the routed model's (`WorkerModelCompatibility`).
    private static func isCodexWorker(_ receipt: ExternalDelegationReceipt) -> Bool {
        if let provider = receipt.provider?.lowercased(), !provider.isEmpty, provider != "auto" {
            return provider == "codex"
        }
        let model = (receipt.model ?? "").lowercased()
        return ["gpt-", "codex-", "o1", "o3", "o4"].contains(where: model.hasPrefix)
    }
}
