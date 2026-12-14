import CockpitInboxFeature
import Foundation
import SessionInsightFeature

/// TC#208: `cockpit_board_set` lets a session set the board status of an issue in its own project's repository
/// without `gh` on its host (Inhouse answered 401, light-host has none). The helper runs on this Mac for remote workers
/// too (ADR 0063 §5), checks only the form and the calling tile, and writes the request beside the inbox. The app
/// (`Sources/AppShell/CockpitBoardStatusRequests.swift`) re-checks session, project and repository, applies the
/// board rules and writes with its own adapter; the helper waits briefly and returns the app's outcome.
extension DelegationMCPServer {
    /// Tests set 0; the app works the requests every few seconds.
    nonisolated(unsafe) static var boardStatusWait: TimeInterval = 12

    /// The dispatch's fallback: board status, peer bus, release channel tools or unknown-tool answer.
    func boardStatusOrUnknown(_ name: String?, arguments: [String: Any]) throws -> [String: Any] {
        if name == PeerBusToolDefinitions.name {
            return try peerBusResult(arguments)
        }
        guard name == BoardStatusToolDefinitions.name else {
            return try releaseChannelOrUnknown(name, arguments: arguments)
        }
        return try boardStatusResult(arguments)
    }

    func boardStatusResult(_ arguments: [String: Any]) throws -> [String: Any] {
        guard case let .managedSelf(session) = try controlAuthority(arguments) else {
            throw BoardStatusToolError.ownTileOnly
        }
        let forms = try BoardStatusForm.batch(arguments)
        guard let entry = SessionInsightStore(inbox: inbox).read()?.sessions
            .first(where: { $0.id.lowercased() == session }) else { throw BoardStatusToolError.ownTileOnly }
        let store = BoardStatusStore(inbox: inbox)
        if forms.count == 1, let form = forms.first {
            return try applySingleBoardStatus(form, session: session, projectID: entry.projectID, store: store)
        }
        var results: [BoardStatusReceipt] = []
        for form in forms {
            let receipt = try enqueueOrFetchBoardStatus(
                form,
                session: session,
                projectID: entry.projectID,
                store: store,
            )
            results.append(receipt)
        }
        let deadline = Date().addingTimeInterval(Self.boardStatusWait)
        let awaited = results.map { receipt in
            store.awaitOutcome(receipt, timeout: max(0, deadline.timeIntervalSinceNow))
        }
        return batchReply(awaited)
    }

    private func applySingleBoardStatus(
        _ form: BoardStatusForm, session: String, projectID: String, store: BoardStatusStore,
    ) throws -> [String: Any] {
        let receipt = try enqueueOrFetchBoardStatus(form, session: session, projectID: projectID, store: store)
        return reply(store.awaitOutcome(receipt, timeout: Self.boardStatusWait))
    }

    private func enqueueOrFetchBoardStatus(
        _ form: BoardStatusForm, session: String, projectID: String, store: BoardStatusStore,
    ) throws -> BoardStatusReceipt {
        if let existing = store.receipt(id: form.id) {
            guard existing.sessionID == session else { throw BoardStatusToolError.notFound }
            guard existing.sameIntent(as: form) else { throw BoardStatusToolError.conflict }
            return existing
        }
        let receipt = BoardStatusReceipt(
            id: form.id, sessionID: session, projectID: projectID.lowercased(), repository: form.repository,
            number: form.number, status: form.status, createdAt: Date(), phase: .queued,
        )
        try store.save(receipt)
        return receipt
    }

    private func batchReply(_ receipts: [BoardStatusReceipt]) -> [String: Any] {
        let lines = receipts.map { receipt in
            let ticket = "\(receipt.repository)#\(receipt.number)"
            return switch receipt.phase {
            case .done: "done: \(ticket) → „\(receipt.status)“"
            case .refused: "refused: \(ticket) (\(receipt.reason ?? ""))"
            case .queued: "queued: \(ticket)"
            }
        }
        let anyRefused = receipts.contains { $0.phase == .refused }
        var result = MCPStdio.text(lines.joined(separator: "\n"), isError: anyRefused)
        result["structuredContent"] = [
            "items": receipts.map { [
                "request_id": $0.id, "ticket": "\($0.repository)#\($0.number)", "status": $0.status,
                "phase": $0.phase.rawValue, "reason": $0.reason ?? "",
            ] },
        ]
        return result
    }

    private func reply(_ receipt: BoardStatusReceipt) -> [String: Any] {
        let ticket = "\(receipt.repository)#\(receipt.number)"
        let text = switch receipt.phase {
        case .done: "done: \(ticket) steht auf „\(receipt.status)“."
        case .refused: "refused: \(ticket) bleibt unverändert. \(receipt.reason ?? "")"
        case .queued: "queued: Die App hat \(ticket) noch nicht bearbeitet "
            + "(erst nach dem ersten Board-Takt oder beschäftigt). "
            + "Nichts ist gesetzt; mit derselben request_id erneut aufrufen, erst done ist geschrieben."
        }
        var result = MCPStdio.text(text, isError: receipt.phase == .refused)
        result["structuredContent"] = [
            "request_id": receipt.id, "ticket": ticket, "status": receipt.status,
            "phase": receipt.phase.rawValue, "reason": receipt.reason ?? "",
        ]
        return result
    }
}

/// The checked arguments; which repository belongs to the caller's project, the app decides.
struct BoardStatusForm: Equatable {
    let id: String
    let repository: String
    let number: Int
    let status: String

    init(_ arguments: [String: Any]) throws {
        guard let id = (arguments["request_id"] as? String).flatMap(UUID.init(uuidString:)) else {
            throw DelegationToolError.invalid("request_id")
        }
        let ticket = (arguments["ticket"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        try self.init(id: id.uuidString.lowercased(), ticket: ticket, status: arguments["status"] as? String)
    }

    init(id: String, ticket: String, status: String?) throws {
        let parts = ticket.split(separator: "#")
        guard parts.count == 2, let number = Int(parts[1]), number > 0,
              parts[0].wholeMatch(of: /[\w.-]+\/[\w.-]+/) != nil else {
            throw DelegationToolError.invalid("ticket (owner/repo#12)")
        }
        guard let status, BoardStatusToolDefinitions.statuses.contains(status) else {
            throw BoardStatusToolError.status
        }
        self.id = id
        repository = String(parts[0])
        self.number = number
        self.status = status
    }

    static func batch(_ arguments: [String: Any]) throws -> [BoardStatusForm] {
        guard let baseID = (arguments["request_id"] as? String).flatMap(UUID.init(uuidString:)) else {
            throw DelegationToolError.invalid("request_id")
        }
        let status = arguments["status"] as? String
        if let rawList = arguments["tickets"] {
            guard let list = rawList as? [String], !list.isEmpty, list.count <= DelegationRequest.maxWaveTickets else {
                throw DelegationToolError.invalid("tickets")
            }
            var seen: Set<String> = []
            var forms: [BoardStatusForm] = []
            for raw in list {
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                guard seen.insert(trimmed.lowercased()).inserted else { continue }
                let idx = forms.count
                let reqID = idx == 0 ? baseID.uuidString.lowercased() : "\(baseID.uuidString.lowercased())-\(idx)"
                try forms.append(BoardStatusForm(id: reqID, ticket: trimmed, status: status))
            }
            return forms
        }
        return try [BoardStatusForm(arguments)]
    }
}

/// One request and its outcome, one file per request beside the inbox. The app's copy of this contract is
/// `CockpitBoardStatusRequests.Receipt`; both sides pin the same JSON in their tests.
struct BoardStatusReceipt: Codable, Equatable {
    enum Phase: String, Codable { case queued, done, refused }

    var id: String
    var sessionID: String
    var projectID: String
    var repository: String
    var number: Int
    var status: String
    var createdAt: Date
    var phase: Phase
    var reason: String?
    var decidedAt: Date?

    func sameIntent(as form: BoardStatusForm) -> Bool {
        repository.lowercased() == form.repository.lowercased() && number == form.number && status == form.status
    }
}

struct BoardStatusStore {
    let directory: URL

    init(inbox: DelegationInbox) {
        directory = inbox.directory.deletingLastPathComponent()
            .appending(path: "BoardStatus", directoryHint: .isDirectory)
    }

    func receipt(id: String) -> BoardStatusReceipt? {
        guard let data = try? Data(contentsOf: directory.appending(path: id + ".json")) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(BoardStatusReceipt.self, from: data)
    }

    func save(_ receipt: BoardStatusReceipt) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(receipt).write(to: directory.appending(path: receipt.id + ".json"), options: .atomic)
    }

    func awaitOutcome(_ receipt: BoardStatusReceipt, timeout: TimeInterval) -> BoardStatusReceipt {
        let deadline = Date().addingTimeInterval(timeout)
        var current = receipt
        while current.phase == .queued, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.5)
            current = self.receipt(id: receipt.id) ?? current
        }
        return current
    }
}

enum BoardStatusToolError: LocalizedError {
    case ownTileOnly, notFound, conflict, status

    var errorDescription: String? {
        switch self {
        case .ownTileOnly: "Nur eine Cockpit-Kachel setzt den Board-Status, für ihr eigenes Projekt."
        case .notFound: "Keine Quittung für diese request_id aus dieser Kachel."
        case .conflict: "Die request_id gehört zu einem anderen Ticket oder Status; eine neue UUID verwenden."
        case .status:
            "status: nur \(BoardStatusToolDefinitions.statuses.joined(separator: ", ")); die übrigen setzt das Cockpit."
        }
    }
}

enum BoardStatusToolDefinitions {
    static let name = "cockpit_board_set"
    /// Board plan §4.2 „Wer setzt“ + TC#216 („Umgesetzt“ nach Lead-Abnahme & Integration auf Default-Branch) +
    /// TC#358 („Abgenommen“ nur mit geschlossenem Issue und „## Journey-Abnahme: bestanden“; die App prüft).
    static let statuses = ["Zugeordnet", "Briefing", "Bereit", "Wartet auf dich", "Umgesetzt", "Abgenommen"]

    static var tool: [String: Any] {
        [
            "name": name,
            // ADR 0071 §3: kept short; the refusal names the board rules („Bereit“ needs a complete briefing).
            "description": "Setzt den Board-Status (einzeln oder Welle) über die App, ohne gh. queued: erneut.",
            "inputSchema": DelegationToolDefinitions.schema(properties: [
                "cwd": ["type": "string"],
                "request_id": ["type": "string", "format": "uuid"],
                "ticket": ["type": "string", "description": "owner/repo#12"],
                "tickets": ["type": "array", "items": ["type": "string"], "description": "Welle: owner/repo#12"],
                "status": ["type": "string", "enum": statuses],
            ], required: ["cwd", "request_id", "status"]),
        ]
    }
}
