import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import GitHubBoardAdapter

/// TC#208: the app's side of `cockpit_board_set`. A session on any host (its helper runs on this Mac, ADR 0063 §5)
/// leaves one request file beside the inbox; the app checks the session's project from its own state, that the
/// issue's repository belongs to that project's folder, the board rules (plan §4.2: only the statuses of intake,
/// lead and reviewer, never over a status the Cockpit holds; „Bereit“ only with a complete briefing, §6.1), and
/// writes with its own adapter (Keychain token, no `gh`). Every request ends `done` or `refused` with a reason;
/// none stays queued silently. The helper's copy of the file contract is `BoardStatusReceipt`.
enum CockpitBoardStatusRequests {
    enum Phase: String, Codable { case queued, done, refused }

    struct Receipt: Codable, Equatable {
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

        var reference: BoardIssueReference {
            BoardIssueReference(repository: repository, number: number)
        }
    }

    /// The asking session as the app knows it: its project and that project's registered folder.
    struct Caller: Equatable {
        let projectID: String
        let project: String
        let folder: String
    }

    /// Plan §4.2 „Wer setzt“ + TC#216 („Umgesetzt“ nach Lead-Abnahme & Integration auf Default-Branch) + TC#358
    /// („Abgenommen“ with the acceptance proof, `CockpitBoardStatusRequests+Evidence.swift`).
    static let allowed: [BoardColumn] = [.zugeordnet, .briefing, .bereit, .wartetAufDich, .umgesetzt, .abgenommen]
    /// Statuses the Cockpit holds (a binding, a proof, a delivery); a session's write would undo them.
    static let held: Set<BoardColumn> = [.inArbeit, .abnahme, .umgesetzt, .bittePruefen, .erledigt, .abgenommen]
    /// Columns from which a lead may advance a ticket to „Umgesetzt“ (TC#216).
    static let implementedSourceColumns: Set<BoardColumn> = [.inArbeit, .abnahme, .bereit, .briefing]
    /// A request its caller no longer waits for is refused instead of written late.
    static let maximumAge: TimeInterval = 15 * 60
    /// A decided receipt stays for the caller's retry with the same request_id; the loop reads every file.
    static let keptFor: TimeInterval = 24 * 60 * 60

    /// The refusal for a status the Cockpit holds; for "In Arbeit" it names the lead's way out (TC#282).
    static func heldText(_ column: BoardColumn) -> String {
        let text = "Das Issue steht in „\(column.rawValue)“; diesen Status führt das Cockpit."
        guard column == .inArbeit else { return text }
        return text + " Nach dem Bericht entscheidet der Lead mit cockpit_lead_decision (changesRequested oder "
            + "accepted mit delivery_not_applicable für commit); bei geschlossener Worker-Kachel geht das Ticket "
            + "dann beim nächsten Board-Takt nach „Bereit“. Ist die Arbeit erledigt, das Issue schließen."
    }

    static func directory(of inbox: DelegationInbox) -> URL {
        inbox.directory.deletingLastPathComponent().appending(path: "BoardStatus", directoryHint: .isDirectory)
    }

    /// The refusal before any board read, or nil. `owns`: the repository (or a former name) is the origin of
    /// the caller's project folder (`CockpitBoardStart.folder`).
    static func refusal(for request: Receipt, caller: Caller?, owns: Bool, now: Date) -> String? {
        if now.timeIntervalSince(request.createdAt) > maximumAge {
            return "Die Anfrage ist älter als 15 Minuten; mit neuer request_id erneut."
        }
        guard let column = BoardColumn(rawValue: request.status), allowed.contains(column) else {
            return "„\(request.status)“ setzt nur das Cockpit selbst."
        }
        guard let caller else { return "Die Session ist im Cockpit nicht offen oder ihr Projekt nicht registriert." }
        guard caller.projectID.lowercased() == request.projectID.lowercased() else {
            return "Die Session gehört inzwischen zu einem anderen Projekt."
        }
        guard owns else { return "\(request.repository) gehört nicht zum Projekt „\(caller.project)“ dieser Session." }
        return nil
    }

    /// The board rule for one move; the comments are read only for the two moves a proof opens (TC#358).
    private static func transitionRefusal(
        from current: BoardItem, to target: BoardColumn, comments: () async throws -> [String],
    ) async throws -> String? {
        if target == .abgenommen {
            return try await acceptedRefusal(current, comments: comments())
        }
        if current.column == .umgesetzt, target == .bereit {
            return try await failedJourneyRefusal(comments: comments())
        }
        return transitionRefusal(from: current.column, to: target)
    }

    private static func transitionRefusal(from current: BoardColumn, to target: BoardColumn) -> String? {
        if target == .umgesetzt {
            guard implementedSourceColumns.contains(current) else {
                return held.contains(current) ? heldText(current)
                    : "Aus „\(current.rawValue)“ nicht direkt nach „Umgesetzt“."
            }
            return nil
        }
        return held.contains(current) ? heldText(current) : nil
    }

    /// Reads the issue, applies the board rules and writes; a stale write reads again once (plan §9.2).
    static func apply(
        _ request: Receipt, on board: any BoardPort, body: @Sendable (BoardIssueReference) async throws -> String,
        comments: @Sendable (BoardIssueReference) async throws -> [String],
    ) async -> (phase: Phase, reason: String?) {
        guard let column = BoardColumn(rawValue: request.status) else { return (.refused, "Unbekannter Status.") }
        do {
            for attempt in 0 ..< 2 {
                let current = try await board.item(request.reference)
                if current.column == column {
                    return (.done, nil)
                }
                if let text = try await transitionRefusal(
                    from: current, to: column, comments: { try await comments(request.reference) },
                ) {
                    return (.refused, text)
                }
                if column == .bereit, let gaps = try await readyRefusal(body: body(request.reference)) {
                    return (.refused, gaps)
                }
                let rework = current.column == .umgesetzt && column == .bereit
                var next = rework ? reworked(current) : current
                next.column = column
                do {
                    _ = try await board.write(next, expectedRevision: current.revision)
                    if rework {
                        try? await board.comment(on: request.reference, text: reworkComment)
                    }
                    return (.done, nil)
                } catch BoardPortError.staleRevision where attempt == 0 {
                    continue
                }
            }
            return (.refused, "Das Issue änderte sich während des Schreibens; erneut versuchen.")
        } catch BoardPortError.staleRevision {
            return (.refused, "Das Issue änderte sich während des Schreibens; erneut versuchen.")
        } catch BoardPortError.notFound {
            return (.refused, "\(request.reference.text) steht nicht auf dem Board.")
        } catch {
            return (.refused, "GitHub: \(error.localizedDescription)")
        }
    }

    /// The open requests; decided ones older than `keptFor` are removed. Off the main actor.
    static func queued(in directory: URL, now: Date) -> [(file: URL, request: Receipt)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file),
                  let request = try? decoder.decode(Receipt.self, from: data) else { return nil }
            if request.phase != .queued, now.timeIntervalSince(request.decidedAt ?? request.createdAt) > keptFor {
                try? FileManager.default.removeItem(at: file)
            }
            return request.phase == .queued ? (file, request) : nil
        }
    }

    static func save(_ receipt: Receipt, to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(receipt).write(to: file, options: .atomic)
    }

    /// Runs `work` every two seconds once started; one loop per app.
    @MainActor
    final class Desk {
        static let shared = Desk()
        private var loop: Task<Void, Never>?

        func start(_ work: @escaping @MainActor () async -> Void) {
            guard loop == nil else { return }
            loop = Task { @MainActor in
                // Abfrageschleife: liest nur den Ordner der Board-Anfragen (Task.detached), schreibt nur bei
                // einer offenen Anfrage. Grenze: ein Durchgang je 2 s, endet mit der App.
                while !Task.isCancelled {
                    await work()
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }
}

extension CockpitRootView {
    /// TC#208: starts the loop that answers `cockpit_board_set`; called from the board slot, idempotent.
    func startBoardStatusRequests() {
        CockpitBoardStatusRequests.Desk.shared.start { [self] in await answerBoardStatusRequests() }
    }

    func answerBoardStatusRequests() async {
        let directory = CockpitBoardStatusRequests.directory(of: .standard)
        let now = Date()
        let open = await Task.detached { CockpitBoardStatusRequests.queued(in: directory, now: now) }.value
        for (file, request) in open {
            var decided = request
            (decided.phase, decided.reason) = await decide(request, now: now)
            decided.decidedAt = now
            let receipt = decided
            let saved = await Task.detached { () -> String? in
                do {
                    try CockpitBoardStatusRequests.save(receipt, to: file)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            let line = "\(receipt.reference.text) → \(receipt.status) \(receipt.phase.rawValue)"
                + (receipt.reason.map { ": " + $0 } ?? "")
            CockpitOrchestrationLog.logger.notice("board status: \(line, privacy: .public)")
            if let saved {
                CockpitOrchestrationLog.logger.error("board status receipt: \(saved, privacy: .public)")
            }
        }
    }

    private func decide(
        _ request: CockpitBoardStatusRequests.Receipt, now: Date,
    ) async -> (CockpitBoardStatusRequests.Phase, String?) {
        let adapter = CockpitBoardComposition.shared.connectedAdapter
        let caller = boardStatusCaller(request.sessionID)
        var owns = false
        if let caller {
            let aliases = await adapter?.knownNames(of: request.repository) ?? [request.repository]
            let folder = await Task.detached {
                CockpitBoardStart.folder(for: request.repository, aliases: aliases, in: [caller.folder])
            }.value
            owns = folder != nil
        }
        if let reason = CockpitBoardStatusRequests.refusal(for: request, caller: caller, owns: owns, now: now) {
            return (.refused, reason)
        }
        guard let adapter else { return (.refused, "Das Board ist in der App nicht verbunden.") }
        let outcome = await CockpitBoardStatusRequests.apply(
            request, on: adapter.freshReads, body: { try await adapter.body(of: $0) },
            comments: { try await adapter.comments(of: $0) },
        )
        if outcome.phase == .done {
            await adapter.noteOwnWrite()
        }
        return outcome
    }

    private func boardStatusCaller(_ sessionID: String) -> CockpitBoardStatusRequests.Caller? {
        guard let session = workspaceSessions.first(where: {
            $0.id.rawValue.uuidString.lowercased() == sessionID.lowercased()
        }), let project = projectController.listedProjects.first(where: { $0.id == session.projectID }) else {
            return nil
        }
        return .init(
            projectID: project.id.rawValue.uuidString, project: project.name, folder: project.canonicalPath,
        )
    }
}
