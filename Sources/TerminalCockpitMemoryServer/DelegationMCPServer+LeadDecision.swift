import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// `cockpit_lead_decision` (briefing #26): the bound project lead hands in its acceptance decision
/// through the inbox desk; the app re-checks lead binding, revision and the merge-conflict gate.
/// Only the lead tile itself may call it; an external agent never decides an acceptance.
extension DelegationMCPServer {
    /// Tests set 0; the app works the desk every few seconds.
    nonisolated(unsafe) static var leadDecisionWait: TimeInterval = 12

    func leadDecisionResult(_ arguments: [String: Any]) throws -> [String: Any] {
        guard case let .managedSelf(session) = try controlAuthority(arguments) else {
            throw SessionControlRefusal.foreignTarget
        }
        let caller = "session:" + session
        let desk = InboxDecisionDesk(inbox: inbox)
        let id = try requiredMessageText(arguments, "request_id")
        if arguments["source_revision"] == nil {
            // A decision without its revision is refused as such; before, it silently read a receipt and
            // answered REQUEST_NOT_FOUND (0d792e15 at candidate 1873).
            guard Self.decisionKeys.allSatisfy({ arguments[$0] == nil || arguments[$0] is NSNull }) else {
                throw OrchestratorMessageError.invalid(
                    "source_revision fehlt; ohne sie liest der Aufruf nur die Quittung",
                )
            }
            let receipt = try desk.status(id: id)
            guard receipt.request.caller == caller else { throw InboxDecisionDeskError.notFound }
            return try leadDecisionReply(receipt)
        }
        let decision = try Self.leadDecision(arguments)
        let request = try InboxActionRequest(
            id: id, eventID: decision.eventID, action: .leadDecision, text: nil, eventRevision: 0, caller: caller,
            leadDecision: decision,
        )
        return try leadDecisionReply(Self.awaitOutcome(
            desk.submit(request),
            desk: desk,
            timeout: Self.leadDecisionWait,
        ))
    }

    /// The arguments that make a call a decision rather than a receipt read.
    static let decisionKeys = [
        "delegation_id", "work_package", "outcome", "reason", "next_action", "evidence", "checked_criteria",
        "delivery_evidence", "delivery_not_applicable", "ticket", "completes_ticket",
    ]

    static func leadDecision(_ arguments: [String: Any]) throws -> InboxLeadDecision {
        let package = (arguments["work_package"] as? String).map {
            $0.hasPrefix("work-package|") ? String($0.dropFirst("work-package|".count)) : $0
        }
        guard let outcome = (arguments["outcome"] as? String).flatMap(LeadHandbackDecision.Outcome.init(rawValue:)),
              package.map({ UUID(uuidString: $0) != nil }) ?? true,
              let revision = (arguments["source_revision"] as? String)?.trimmed.lowercased()
        else { throw OrchestratorMessageError.invalid(refusedField(arguments)) }
        let ticket = try decisionTicket(arguments["ticket"])
        let made: InboxLeadDecision
        do {
            made = try decision(arguments, package: package, revision: revision, outcome: outcome, ticket: ticket)
        } catch InboxDecisionDeskError.invalid {
            throw OrchestratorMessageError.invalid(refusedField(arguments))
        }
        // TC#258: a ticket verdict's `accepted` is the board's E2E proof itself; the app refuses it as well.
        guard !made.isTicketVerdict || made.outcome != .accepted || made.evidence.contains(where: namesVisibleCheck)
        else { throw OrchestratorMessageError.invalid(ticketVerdictNeedsVisibleCheck) }
        return made
    }

    static let ticketVerdictNeedsVisibleCheck = "evidence: ein accepted nur mit ticket braucht eine Zeile, "
        + "die mit „E2E:“, „Sichtbeleg:“ oder „Sichtprüfung:“ beginnt"

    private static func decision(
        _ arguments: [String: Any], package: String?, revision: String, outcome: LeadHandbackDecision.Outcome,
        ticket: Int?,
    ) throws -> InboxLeadDecision {
        func texts(_ key: String) -> [String]? {
            (arguments[key] as? [Any])?.compactMap { ($0 as? String)?.trimmed }.filter { !$0.isEmpty }
        }
        func map(_ key: String) -> [String: String]? {
            (arguments[key] as? [String: Any])?.compactMapValues { ($0 as? String)?.trimmed }
        }
        return try InboxLeadDecision(
            delegationID: (arguments["delegation_id"] as? String)?.trimmed, workPackageID: package.flatMap(UUID.init),
            sourceRevision: revision, outcome: outcome, reason: (arguments["reason"] as? String)?.trimmed ?? "",
            nextAction: (arguments["next_action"] as? String)?.trimmed ?? "", evidence: texts("evidence") ?? [],
            checkedCriteria: texts("checked_criteria"), deliveryEvidence: map("delivery_evidence"),
            deliveryNotApplicable: map("delivery_not_applicable"), boardIssue: ticket,
            completesTicket: arguments["completes_ticket"] as? Bool,
        )
    }

    /// TC#202: `ticket` binds the decided delegation to that issue after the fact; only an issue number, since
    /// the delegate's „kein Ticket“ escape has nothing to bind here. Which repository and whether the ticket may
    /// bind, the app decides before it records the decision (`CockpitBoardLeadBindings.lateRefusal`). Without
    /// `delegation_id` and `work_package` it is the lead's verdict on the ticket alone (TC#258).
    static func decisionTicket(_ value: Any?) throws -> Int? {
        guard let value, !(value is NSNull) else { return nil }
        guard let text = ticketText(value), case let .issue(number)? = boardTicket(text) else {
            throw OrchestratorMessageError.invalid(
                "ticket: nur die Issue-Nummer im Repo des Projekts (z. B. 42); „kein Ticket“ gilt hier nicht",
            )
        }
        return number
    }

    /// Names the first field of a refused decision, so the lead sees what to fix: board-25's `accepted` at candidate
    /// 1873 lacked `next_action` and was refused under a text naming none of the fields. `InboxLeadDecision`
    /// stays the authority; this only explains its refusal.
    static func refusedField(_ arguments: [String: Any]) -> String {
        func text(_ key: String) -> Bool {
            guard let value = (arguments[key] as? String)?.trimmed else { return false }
            return !value.isEmpty && value.utf8.count <= 2000
        }
        let revision = (arguments["source_revision"] as? String)?.trimmed.lowercased() ?? ""
        let evidence = (arguments["evidence"] as? [Any])?.compactMap { ($0 as? String)?.trimmed }
            .filter { !$0.isEmpty } ?? []
        let package = (arguments["work_package"] as? String)
            .map { $0.hasPrefix("work-package|") ? String($0.dropFirst("work-package|".count)) : $0 }
        let delegation = (arguments["delegation_id"] as? String)?.trimmed
        let ticketed = arguments["ticket"].map { !($0 is NSNull) } == true
        let checks: [(field: String, valid: Bool)] = [
            (
                "outcome: accepted, changesRequested oder externalDeliveryGate",
                (arguments["outcome"] as? String).flatMap(LeadHandbackDecision.Outcome.init(rawValue:)) != nil,
            ),
            ("work_package: work-package|<UUID>", package.map { UUID(uuidString: $0) != nil } ?? true),
            (
                "delegation_id, work_package oder ticket",
                delegation.map(ExternalDelegationReceipt.isValidID) ?? (package != nil || ticketed),
            ),
            (
                "source_revision: voller Commit mit 40 Hexzeichen",
                revision.count == 40 && revision.allSatisfy(\.isHexDigit),
            ),
            ("reason: 1–2000 Bytes", text("reason")),
            ("next_action: 1–2000 Bytes, Pflicht auch bei accepted", text("next_action")),
            (
                "evidence: 1–8 Einträge mit je höchstens 2000 Bytes",
                (1 ... 8).contains(evidence.count) && evidence.allSatisfy { $0.utf8.count <= 2000 },
            ),
        ]
        return checks.first { !$0.valid }?.field ?? "Entscheidung ungültig"
    }

    /// The app works the desk every few seconds; wait briefly so the lead gets the outcome, not
    /// just `queued`. Ceiling: a fixed wait on the helper thread; a later call reads the receipt.
    static func awaitOutcome(
        _ receipt: InboxActionReceipt, desk: InboxDecisionDesk, timeout: TimeInterval,
    ) -> InboxActionReceipt {
        let deadline = Date().addingTimeInterval(timeout)
        var current = receipt
        while [.queued, .unknown].contains(current.phase), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.5)
            current = (try? desk.status(id: receipt.request.id)) ?? current
        }
        return current
    }

    private func leadDecisionReply(_ receipt: InboxActionReceipt) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(receipt)
        let decision = receipt.request.leadDecision
        let issue = receipt.phase == .done ? decision?.boardIssue : nil
        let warning = receipt.phase == .failed ? nil : missingBoardEvidenceWarning(decision)
            ?? issue.map { Self.ticketHint($0, verdict: decision?.isTicketVerdict == true) }
        var result = MCPStdio.text(
            (String(bytes: data, encoding: .utf8) ?? "") + (warning.map { "\n" + $0 } ?? ""),
            isError: [.failed, .unknown].contains(receipt.phase),
        )
        var structured = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        structured["warning"] = warning
        result["structuredContent"] = structured
        return result
    }

    /// TC#258: a ticket verdict binds nothing; the slot lifts the ticket once its commit is merged and delivered.
    static func ticketHint(_ issue: Int, verdict: Bool) -> String {
        verdict
            ? "HINWEIS: Urteil zu Ticket #\(issue) erfasst; der Board-Slot hebt es binnen 60 s, sobald der Commit "
            + "gemergt und geliefert ist."
            : "HINWEIS: Ticket #\(issue) vorgemerkt; der Board-Slot bindet es binnen 60 s."
    }

    static let missingBoardEvidence = "WARNUNG: Ohne ausgeführten Sichtbeleg im Vertrag bleibt das Board-Ticket "
        + "in „In Arbeit“; accepted braucht eine evidence-Zeile mit „E2E:“, „Sichtbeleg:“ oder „Sichtprüfung:“ "
        + "und bestandenem Ergebnis (nicht offen/ausstehend/fehlgeschlagen). Mit neuer request_id erneut entscheiden."

    /// TC#185: the board moves a goal-less worker's ticket to "Abnahme" only on an `accepted` whose evidence names
    /// a visible check (`CockpitBoardEvidenceSources.leadE2ECandidate`/`isVisibleCheck`, same prefixes here). Without
    /// such a line on a board-bound delegation, or one the decision binds late (TC#202), the receipt warns; the
    /// decision itself is never refused for it.
    func missingBoardEvidenceWarning(_ decision: InboxLeadDecision?) -> String? {
        guard let decision, decision.outcome == .accepted, decision.workPackageID == nil,
              let id = decision.delegationID,
              !decision.evidence.contains(where: Self.namesVisibleCheck),
              decision.boardIssue != nil || boardBound(id) else { return nil }
        return Self.missingBoardEvidence
    }

    static func namesVisibleCheck(_ line: String) -> Bool {
        BoardVisibleCheck.isExecuted(line)
    }

    /// A board start's receipt (agent `board-start`), or a lead's order admitted with `ticket` (TC#169: the app's
    /// book `board-lead-bindings.json` beside the inbox folder, read only for its delegation IDs).
    func boardBound(_ delegationID: String) -> Bool {
        if inbox.externalReceipt(id: delegationID)?.externalAgentID == DelegationInbox.boardStartAgentID {
            return true
        }
        struct Book: Decodable {
            struct Entry: Decodable { let delegationID: String }
            let entries: [Entry]
        }
        let file = inbox.directory.deletingLastPathComponent().appending(path: "board-lead-bindings.json")
        guard let data = try? Data(contentsOf: file), let book = try? JSONDecoder().decode(Book.self, from: data)
        else { return false }
        return book.entries.contains { $0.delegationID == delegationID }
    }
}

enum LeadDecisionToolDefinitions {
    static let name = "cockpit_lead_decision"

    static var tool: [String: Any] {
        let text: [String: Any] = ["type": "string", "minLength": 1, "maxLength": 2000]
        let list: [String: Any] = ["type": "array", "items": text, "minItems": 1, "maxItems": 8]
        let delivery: [String: Any] = [
            "type": "object", "additionalProperties": ["type": "string"],
            "description": "Keys commit/main/remote/installedDelivery/cleanup; only with accepted",
        ]
        // The delegate's escape „kein Ticket“ has nothing to bind here (TC#202); alone it is the ticket's verdict.
        let ticket = DelegationMCPServer.ticketProperty.merging([
            "description": "Issue-Nr.: bindet nachträglich; ohne delegation_id Urteil zum Ticket (TC#258)",
        ]) { $1 }
        let properties: [String: Any] = [
            "cwd": ["type": "string", "description": "Absolute caller working directory"],
            "request_id": ["type": "string", "format": "uuid", "description": "New UUID; same on retries"],
            "delegation_id": ["type": "string", "description": "Original delegation"],
            "work_package": ["type": "string", "description": "work-package|<UUID> from cockpit_inbox_decisions"],
            "source_revision": [
                "type": "string",
                "description": "Full 40-hex reviewed commit; without it only the receipt is read",
            ],
            "outcome": ["type": "string", "enum": ["accepted", "changesRequested", "externalDeliveryGate"]],
            "reason": text, "evidence": list,
            "next_action": text.merging(["description": "Required for every outcome, accepted too"]) { $1 },
            "checked_criteria": ["type": "array", "items": text, "description": "Default: all contract criteria"],
            "delivery_evidence": delivery, "delivery_not_applicable": delivery,
            "ticket": ticket,
            "completes_ticket": ["type": "boolean", "description": DelegationContract.completesTicketField],
        ]
        return [
            "name": name,
            "description": "Projektlead hinterlegt seine geprüfte Abnahmeentscheidung (siehe work_package). Nur die "
                + "zuständige Leadkachel; Revision muss aktuell sein; Merge-Konflikt-Vorcheck sperrt accepted. "
                + "Wiederholung: unverändert erfolgreich. Board-Ticket nach „Abnahme“: accepted braucht evidence "
                + "„E2E: …“/„Sichtbeleg: …“. Standard = Teilauftrag. accepted nach changesRequested nur, wenn die "
                + "Revision schon im Standardbranch liegt.",
            "inputSchema": [
                "type": "object", "properties": properties, "required": ["cwd", "request_id"],
                "additionalProperties": false,
            ],
        ]
    }
}
