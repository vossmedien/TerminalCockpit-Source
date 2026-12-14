import CockpitInboxFeature
import CoreDomain
import Foundation

/// TC#169 + Wave Model (07.12.2026): `cockpit_delegate` names one board ticket (`ticket`), a wave of 1-8 tickets
/// (`tickets`), or states why there is none, plus optional `execution_mode` (`single` | `swarm_wave`).
extension DelegationMCPServer {
    static var ticketProperty: [String: Any] {
        // Short on purpose: the catalog's byte budget (ADR 0071); the app's refusal text explains the rest.
        ["type": "string", "description": "Board-Issue-Nr.; ohne: „kein Ticket: Grund“"]
    }

    static var ticketsProperty: [String: Any] {
        [
            "type": "array", "items": ["type": "string"], "maxItems": DelegationRequest.maxWaveTickets,
            "description": "Welle: 1–8 Issue-Nr.",
        ]
    }

    static var executionModeProperty: [String: Any] {
        [
            "type": "string", "enum": DelegationExecutionMode.allCases.map(\.rawValue),
            "description": "single (Modus B) | swarm_wave (Modus A) | acceptance (Abnahme auf Umgesetzt)",
        ]
    }

    func applyExecutionMode(_ arguments: [String: Any], to request: inout DelegationRequest) throws {
        guard let raw = arguments["execution_mode"] else { return }
        guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              let mode = DelegationExecutionMode(rawValue: text) else {
            throw DelegationToolError.invalid("execution_mode")
        }
        request.executionMode = mode
        request.contract?.executionMode = mode
    }

    func applyBoardTicket(_ arguments: [String: Any], to request: inout DelegationRequest) throws {
        try applyExecutionMode(arguments, to: &request)
        if let listValue = arguments["tickets"] {
            let parsed = try Self.parseWaveTickets(listValue, single: arguments["ticket"])
            request.boardIssues = parsed
            request.boardIssue = parsed.first
            return
        }
        try applySingleBoardTicket(arguments["ticket"], to: &request)
    }

    private func applySingleBoardTicket(_ value: Any?, to request: inout DelegationRequest) throws {
        guard let text = Self.ticketText(value) else {
            if value != nil, !(value is String) {
                throw BoardTicketArgumentError()
            }
            return
        }
        switch Self.boardTicket(text) {
        case let .issue(number)?: request.boardIssue = number
        case let .waiver(reason)?: request.boardIssueWaiver = reason
        case nil: throw BoardTicketArgumentError()
        }
    }

    static func parseWaveTickets(_ listValue: Any, single: Any?) throws -> [Int] {
        guard let rawList = listValue as? [Any], !rawList.isEmpty,
              rawList.count <= DelegationRequest.maxWaveTickets else {
            throw BoardTicketArgumentError()
        }
        var parsed: [Int] = []
        for element in rawList {
            guard let text = ticketText(element), case let .issue(number)? = boardTicket(text),
                  !parsed.contains(number) else {
                throw BoardTicketArgumentError()
            }
            parsed.append(number)
        }
        if let text = ticketText(single) {
            guard case let .issue(first)? = boardTicket(text) else { throw BoardTicketArgumentError() }
            if !parsed.contains(first) {
                parsed.insert(first, at: 0)
            }
        }
        guard parsed.count <= DelegationRequest.maxWaveTickets else { throw BoardTicketArgumentError() }
        return parsed
    }

    static func parseWaveTicketResults(_ value: Any?) throws -> [WaveTicketResult]? {
        guard let value else { return nil }
        guard let array = value as? [[String: Any]], array.count <= DelegationRequest.maxWaveTickets else {
            throw DelegationToolError.invalid("ticket_results")
        }
        let validStatuses = Set(["erfolg", "offen", "blockiert"])
        return try array.map { entry in
            guard let text = ticketText(entry["ticket"]), case let .issue(number)? = boardTicket(text),
                  let status = (entry["status"] as? String)?.trimmed.lowercased(), validStatuses.contains(status),
                  let evidence = (entry["evidence"] as? String)?.trimmed, !evidence.isEmpty else {
                throw DelegationToolError.invalid("ticket_results")
            }
            return WaveTicketResult(ticket: number, status: status, evidence: evidence)
        }
    }

    /// Text, or a JSON number as the issue number (a JSON boolean is no number).
    static func ticketText(_ value: Any?) -> String? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.stringValue
    }

    enum BoardTicket: Equatable {
        case issue(Int)
        case waiver(String)
    }

    /// `42`, `#42`, or `kein Ticket` followed by a reason (any case; `:`, `-` or `–` may separate them).
    static func boardTicket(_ text: String) -> BoardTicket? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        if !digits.isEmpty, digits.count <= 9, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber),
           let number = Int(digits), number > 0 {
            return .issue(number)
        }
        let prefix = "kein ticket"
        guard trimmed.lowercased().hasPrefix(prefix) else { return nil }
        let reason = trimmed.dropFirst(prefix.count)
            .trimmingCharacters(in: CharacterSet(charactersIn: ":-–—").union(.whitespacesAndNewlines))
        return reason.isEmpty ? nil : .waiver(reason)
    }
}

struct BoardTicketArgumentError: LocalizedError {
    var errorDescription: String? {
        "Das Feld „ticket“ ist ungültig: Issue-Nummer im Repo des Projekts (z. B. 42) "
            + "oder „kein Ticket: <Grund>“ (z. B. Board-Pflege, Recherche, Retro)."
    }
}
