import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation

enum CockpitBoardIntakeRun {
    /// The declared identity of the receipt; it grants nothing (`ExternalDelegationReceipt`).
    static let agentID = "board-intake"
    static let retryAfter: TimeInterval = 24 * 60 * 60
    /// One pass stays short: a long backlog goes in batches of this size, one per slot.
    static let maximumBatch = 10
    static let maxAttempts = 20

    /// External receipts bind the original tile even after its account or thread changes.
    static func reportedSession(_ receipt: ExternalDelegationReceipt) -> SessionID? {
        guard receipt.externalAgentID == agentID, receipt.state == .reported, receipt.report?.isStopEndReport == false,
              let id = receipt.sessionID.flatMap(UUID.init(uuidString:)) else { return nil }
        return SessionID(rawValue: id)
    }

    /// What the passes have taken so far; one small file beside `board.json`.
    struct Ledger: Codable, Equatable {
        struct Pass: Codable, Equatable {
            var issues: [BoardIssueReference]
            var submittedAt: Date
            var settled: [String] = []
            var applied: [String]?
            /// Failed status writes: their backoff and those given up (`CockpitBoardIntakeLeadEvents`); nil before.
            var failedWrites: WriteFailures?
        }

        var lastRunAt: Date?
        var dispatched: [String: Date] = [:]
        var passes: [String: Pass] = [:]

        init() {}

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            lastRunAt = try container.decodeIfPresent(Date.self, forKey: .lastRunAt)
            dispatched = try container.decodeIfPresent([String: Date].self, forKey: .dispatched) ?? [:]
            passes = try container.decodeIfPresent([String: Pass].self, forKey: .passes) ?? [:]
        }
    }

    /// The batch for the next pass: waiting in „Eingang“, allowed, in no open pass (`held`) and not taken by a
    /// pass within `retryAfter`; only issues of one repository (the first by reference), the others go in the
    /// next slots. A repository whose folder was just missing (`folder`) waits `missingFolderRetry`, so the
    /// others are not held behind it.
    static func batch(
        _ items: [BoardItem], ledger: Ledger, now: Date, allows: (String) -> Bool,
        receipt: ((String) -> ExternalDelegationReceipt?)? = nil,
    ) -> [BoardItem] {
        let held = held(by: ledger, now: now, receipt: receipt)
        let waiting = waitingForFolder()
        let open = items.filter { item in
            guard item.column == .eingang, allows(item.reference.repository),
                  !held.contains(item.reference.text),
                  !waiting.contains(item.reference.repository.lowercased()) else { return false }
            guard let taken = ledger.dispatched[item.reference.text] else { return true }
            return now.timeIntervalSince(taken) >= retryAfter
        }
        .sorted { $0.reference.text < $1.reference.text }
        guard let repository = open.first?.reference.repository.lowercased() else { return [] }
        return open.filter { $0.reference.repository.lowercased() == repository }.prefix(maximumBatch).map(\.self)
    }

    /// The ledger after a submitted pass; entries of issues that left „Eingang“ are dropped. `passID` keeps
    /// the pass until the Cockpit handled its `LEAD` lines.
    static func recording(
        _ batch: [BoardItem], in ledger: Ledger, waiting: [BoardItem], now: Date, passID: String? = nil,
    ) -> Ledger {
        let open = Set(waiting.filter { $0.column == .eingang }.map(\.reference.text))
        var next = ledger
        next.dispatched = next.dispatched.filter { open.contains($0.key) }
        for item in batch {
            next.dispatched[item.reference.text] = now
        }
        if let passID, !batch.isEmpty {
            next.passes[passID] = Ledger.Pass(issues: batch.map(\.reference), submittedAt: now)
        }
        next.lastRunAt = now
        return next
    }

    /// Stable per batch: a retry after a crash between receipt and ledger finds its own receipt instead of
    /// writing a second request (`attemptID`).
    static func delegationID(for batch: [BoardItem]) -> String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in batch.map(\.reference.text).joined(separator: "\n").utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        return "board-intake-\(String(hash, radix: 16))"
    }

    static func task(for batch: [BoardItem]) -> String {
        let links = batch.map { "- https://github.com/\($0.reference.repository)/issues/\($0.reference.number)" }
        return """
        Eingangsdurchlauf (Board #32, docs/FEATURE_PLAN_GITHUB_BOARD_WORKFLOW.md §5.2). \
        Nur diese Issues im Status „Eingang“:
        \(links.joined(separator: "\n"))

        Je Issue: „## Nutzerwortlaut“ nie ändern; Projekt aus der Board-Allowlist zuordnen; Dubletten prüfen; \
        Pflichtabschnitte nach §6.1 ergänzen, soweit du sie sicher schreiben kannst; den Projektkontext aus \
        ROUTING.md bzw. README des Zielprojekts lesen. Den Status setzt das Cockpit aus deinem Report: du \
        schreibst weder Status noch ein anderes Projektfeld des Boards. Dann genau einer dieser Ausgänge:
        1. bereit: Briefing vollständig, nichts offen; das Cockpit setzt „Bereit“.
        2. frage: nur, wenn Projekt, gewünschtes Verhalten oder Gerät/Ort unklar sind oder die Entscheidung \
        Geld, eine neue Produktionsfreigabe, Zugangsdaten, Irreversibles oder Kommunikation mit Dritten betrifft: \
        genau eine Frage als Kommentar (Label \(BoardIntakeLabel.clarification)); das Cockpit setzt \
        „Wartet auf dich“.
        3. briefing: jede andere offene Entscheidung (Reihenfolge, Technik, Korrektur, Umfang) trifft der \
        Projektlead: ohne Label \(BoardIntakeLabel.clarification); das Cockpit setzt „Briefing“ und weckt den Lead.
        4. dublette: am Treffer „erneut gemeldet“ kommentieren (einen geschlossenen Treffer mit Label \
        \(BoardLabel.reopened) wieder öffnen), dann dieses Issue als Dublette schließen; damit ist es \
        abgeschlossen, ohne eigenes Briefing.
        Keine Worker starten, keinen Code ändern, Nutzergates nie raten. Am Ende ein cockpit_report (höchstens \
        1200 Zeichen) mit genau einer Zeile je Issue, Referenz jeweils die, unter der das Issue danach steht (nach \
        einer Übertragung die neue): für Ausgang 3 \
        „\(BoardIntake.leadLineMark) <owner/repo>#<Nummer>: <die offene Entscheidung in einem Satz>“ (Satz \
        höchstens 80 Zeichen), sonst „\(exitLineMark) <owner/repo>#<Nummer>: <bereit|frage|dublette>“.
        """
    }

    static func request(for batch: [BoardItem], id: String, folder: String, now: Date) -> DelegationRequest {
        // Whole seconds: the inbox stores the time as ISO 8601, and the request read back must equal this one.
        var request = DelegationRequest(
            id: id, task: task(for: batch), provider: nil,
            reason: "Board-Eingang: \(batch.count) Issue(s)", workingDirectory: folder, processAncestors: [],
            sessionID: nil, createdAt: Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down)),
        )
        request.externalAgentID = agentID
        request.targetProject = folder
        request.goal = """
        Eingangsdurchlauf: \(batch.count) Board-Issue(s) zuordnen; jedes endet in „Bereit“, in „Wartet auf dich“ \
        mit genau einer Nutzerfrage, in „Briefing“ mit \(BoardIntake.leadLineMark)-Zeile im Report für den Lead \
        oder als Dublette geschlossen mit Kommentar am Treffer
        """
        request.taskClass = .routine
        // Its reads and comments use this Mac's `gh`; the board status is the Cockpit's own write.
        request.placement = .local
        return request
    }

    /// Writes receipt and request like the MCP helper; an open receipt under the ID is left alone. A request
    /// that cannot be written declines its receipt, so the next slot takes a fresh attempt.
    static func submit(_ request: DelegationRequest, inbox: DelegationInbox) throws {
        guard inbox.externalReceipt(id: request.id) == nil else { return }
        var receipt = ExternalDelegationReceipt(request: request)
        try inbox.save(receipt)
        do {
            try inbox.submit(request)
        } catch {
            receipt.state = .declined
            receipt.reason = error.localizedDescription
            try? inbox.save(receipt)
            throw error
        }
    }

    static func load(_ file: URL) -> Ledger {
        guard let data = try? Data(contentsOf: file) else { return Ledger() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Ledger.self, from: data)) ?? Ledger()
    }

    static func save(_ ledger: Ledger, to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(ledger).write(to: file, options: .atomic)
    }
}

extension CockpitBoardIntakeRun {
    static let exitLineMark = "AUSGANG"
    @MainActor private static var failedWrites: Set<String> = []

    /// The four exits of a pass (plan §5.2); the Cockpit writes their status, never the pass.
    enum Exit: String, CaseIterable {
        case bereit, frage, briefing, dublette

        /// The status the Cockpit writes; a duplicate the pass closed needs none.
        var column: BoardColumn? {
            switch self {
            case .bereit: .bereit
            case .frage: .wartetAufDich
            case .briefing: .briefing
            case .dublette: nil
            }
        }
    }

    /// The exit per issue a pass reported: `LEAD` lines as `briefing` first (the lead decides), then `AUSGANG`
    /// lines with a known exit, the first per issue; references as `BoardIntake.leadDecisions` takes them
    /// (the batch's own, or a transferred intake issue's new one). An unknown or missing exit gives none.
    static func exits(
        in report: String, batch: [BoardIssueReference], intakeRepository: String?,
    ) -> [(reference: BoardIssueReference, exit: Exit)] {
        let lines = report.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let text = line.trimmingCharacters(in: .whitespaces).drop { "-*•#> `„\"".contains($0) }
            guard text.hasPrefix(exitLineMark) else { return nil }
            return BoardIntake.leadLineMark + text.dropFirst(exitLineMark.count)
        }
        var found: [(reference: BoardIssueReference, exit: Exit)] = BoardIntake.leadDecisions(
            in: report, batch: batch, intakeRepository: intakeRepository,
        ).map { ($0.reference, .briefing) }
        let named = BoardIntake.leadDecisions(
            in: lines.joined(separator: "\n"), batch: batch, intakeRepository: intakeRepository,
        )
        for line in named where !found.contains(where: { $0.reference == line.reference }) {
            let word = line.decision.lowercased().split { !$0.isLetter }.first.map(String.init) ?? ""
            if let exit = Exit(rawValue: word) {
                found.append((line.reference, exit))
            }
        }
        return found
    }

    /// Writes `column` with the Cockpit's own board while the issue waits in „Eingang“ (a status set since stays);
    /// a stale write reads again once. True when nothing is left to write; a failure logs once per issue and run.
    @MainActor
    static func write(_ column: BoardColumn, to reference: BoardIssueReference, on board: any BoardPort) async -> Bool {
        do {
            for attempt in 0 ..< 2 {
                let current = try await board.item(reference)
                guard current.column == .eingang else { return true }
                var next = current
                next.column = column
                do {
                    _ = try await board.write(next, expectedRevision: current.revision)
                    CockpitOrchestrationLog.logger.notice(
                        "board intake: \(reference.text, privacy: .public) → \(column.rawValue, privacy: .public)",
                    )
                    return true
                } catch BoardPortError.staleRevision where attempt == 0 {
                    continue
                }
            }
        } catch {
            let reason = error.localizedDescription
            guard failedWrites.insert(reference.text).inserted else { return false }
            CockpitOrchestrationLog.logger.error(
                "board intake status \(reference.text, privacy: .public): \(reason, privacy: .public)",
            )
        }
        return false
    }
}

extension CockpitRootView {
    func isReportedBoardIntake(_ id: SessionID) -> Bool {
        CockpitLeadHandbackObservation.snapshot?.reportedReceipts.contains {
            CockpitBoardIntakeRun.reportedSession($0) == id
        } == true && !isProjectLeadTile(id)
    }

    func runBoardIntakePass() async {
        startBoardStatusRequests() // TC#208: before the holds below; it starts with the first full board pass
        guard !CockpitGlobalStopPolicy.shared.isStopped, !recoveryDecisionGate.holdsAutomaticWork,
              orchestration?.state.settings.confirmsYesNoAutomatically == true,
              !CockpitBoardOverviewSource.shared.readFailed else { return }
        let items = CockpitBoardOverviewSource.shared.entries.map(\.item)
        await CockpitBoardIntake.shared.runPass(
            items: items, folders: projectController.listedProjects.map(\.canonicalPath),
            isFolderStopped: { [guardrails = boardStartGuard()] in guardrails.projectStopped(folder: $0) },
            wake: { [self] in
                await wakeBoardIntakeLead(repository: $0.reference.repository, text: BoardIntake.leadEvent($0))
            },
        )
        await CockpitBoardIntakeLeadEvents.sendLegacyOnce(items: items) { [self] repository, text in
            await wakeBoardIntakeLead(repository: repository, text: text)
        }
    }
}
