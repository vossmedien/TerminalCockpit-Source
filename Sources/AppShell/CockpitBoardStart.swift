import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import GitHubBoardAdapter
import PersistenceAPI
import Synchronization

/// Result of one "Starten" click, in words for the issue detail.
enum CockpitBoardStartOutcome: Equatable {
    case started
    case alreadyRunning
    case refused(String)
}

/// "Bereit" to "In Arbeit" in one click (AC-O4, board plan P3). The click writes a delegation through the
/// inbox the MCP tool `cockpit_delegate` uses (approval, global STOP, account choice, own worktree); project
/// stop and file lease it checks before writing (`CockpitBoardStartGuard`, TC#303). `BoardWorkflow.start`
/// then writes binding and `In Arbeit`.
@MainActor
enum CockpitBoardStart {
    /// The declared identity of the receipt; it grants nothing (`ExternalDelegationReceipt`).
    nonisolated static let agentID = "board-start"
    static var inFlight = Set<BoardIssueReference>() // also read by a lead's admission (TC#169)

    /// Why the button is off, or nil when the item may start. A hold at launch is a user decision and
    /// does not block a click; a global STOP does (the delegation path refuses it as well). A binding
    /// does not switch it off: the click decides whether it still holds (`CockpitBoardStaleBinding`).
    static func disabledReason(
        for entry: BoardOverviewEntry, among entries: [BoardOverviewEntry], stopped: Bool,
        projectStopped: Bool = false,
        limits: BoardWIPLimitSettings = CockpitBoardWIPLimitStore.load(),
        bindings: CockpitBoardLeadBindings = .shared,
        snapshotAt: Date? = CockpitBoardOverviewSource.shared.fetchedAt,
    ) -> String? {
        guard entry.item.column == .bereit else { return unstartable }
        if stopped {
            return String(localized: "Globaler Stopp ist aktiv.", bundle: .main)
        }
        if projectStopped {
            return String(
                localized: "Projektstopp ist aktiv; nichts gestartet. Erst den Stopp aufheben.", bundle: .main,
            )
        }
        if entry.item.openSubIssues > 0 {
            let count = entry.item.openSubIssues
            return String(
                localized: "Eltern-Issue hat noch \(count) offene Sub-Issues; zuerst die Sub-Issues abarbeiten.",
                bundle: .main,
            )
        }
        // One shared WIP check over in-work items, unmirrored lead reservations and in-flight starts (TC#312).
        return bindings.clickHold(entry, among: entries, limits: limits, inFlight: inFlight, snapshotAt: snapshotAt)
    }

    /// The registered folder whose `origin` is this repository or one of its earlier names (#31); nil without one.
    nonisolated static func folder(
        for repository: String, aliases: [String] = [], in folders: [String], remote: (String) -> String? = originURL,
    ) -> String? {
        let wanted = Set(([repository] + aliases).map { $0.lowercased() })
        return folders.first { folder in
            remote(folder).flatMap(slug(ofRemote:)).map(wanted.contains) == true
        }
    }

    nonisolated static func slug(ofRemote url: String) -> String? {
        guard let range = url.range(of: "github.com", options: .caseInsensitive) else { return nil }
        var rest = url[range.upperBound...].drop { $0 == ":" || $0 == "/" }
        if rest.hasSuffix("/") {
            rest = rest.dropLast()
        }
        if rest.lowercased().hasSuffix(".git") {
            rest = rest.dropLast(4)
        }
        return rest.split(separator: "/").count == 2 ? rest.lowercased() : nil
    }

    nonisolated static func originURL(ofFolder folder: String) -> String? {
        let config = URL(fileURLWithPath: folder).appending(path: ".git/config")
        guard let text = try? String(contentsOf: config, encoding: .utf8) else { return nil }
        var inOrigin = false
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                inOrigin = trimmed == #"[remote "origin"]"#
            }
            if inOrigin, trimmed.hasPrefix("url") {
                return trimmed.split(separator: "=", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) }
            }
        }
        return nil
    }

    /// One click. A second click on the same issue while the first runs does nothing; after it, the
    /// binding on the board refuses another start while its work runs.
    static func start(
        _ entry: BoardOverviewEntry, adapter: GitHubBoardAdapter, environment: Environment,
        delegations: (String, String) -> any BoardDelegationStarting,
    ) async -> CockpitBoardStartOutcome {
        let reference = entry.item.reference, guardrails = environment.guardrails
        await CockpitBoardLeadBindings.shared.load()
        // No await between the shared WIP/reservation check and the in-flight claim: main actor, one step (TC#312).
        if let reason = disabledReason(for: entry, among: environment.entries, stopped: environment.stopped) {
            return .refused(reason)
        }
        guard inFlight.insert(reference).inserted else { return .alreadyRunning }
        defer { inFlight.remove(reference) }
        let aliases = await adapter.knownNames(of: reference.repository)
        guard let folder = folder(for: reference.repository, aliases: aliases, in: guardrails.folders) else {
            return .refused(String(
                localized: "Kein registriertes Projekt gehört zu \(reference.repository).", bundle: .main,
            ))
        }
        if let refusal = guardrails.stopRefusal(folder: folder) {
            return .refused(refusal)
        }
        do {
            let body = try await adapter.body(of: reference), files = BoardBriefing.ownedFiles(in: body)
            let missing = BoardBriefing.missingSections(in: body) // TC#333: never a claim of unknown scope
            let delegation = CockpitBoardDelegations.delegationID(for: entry.item)
            if let refusal = await CockpitBoardHousekeeping.briefingRefusal(
                missing: missing, files: files, item: entry.item, board: adapter,
            ) ?? guardrails.overlapRefusal(folder: folder, files: files, delegation: delegation) {
                return .refused(refusal)
            }
            // TC#41: a finished round's binding does not hold the start, its lead decision joins the new task.
            // TC#182: items read fresh, a Status move alone leaves the issue's ETag.
            let (board, context) = try await CockpitBoardStaleBinding.released(
                reference, on: adapter.freshReads, openSessions: environment.openSessions, inbox: environment.inbox,
            )
            // The reopen rule ("## Ursache") is BoardWorkflow's, not repeated here.
            _ = try await BoardWorkflow(board: board).start(
                reference, body: body, delegations: delegations(folder, guardrails.briefing(folder, body + context)),
            )
            return .started
        } catch {
            return outcome(for: error)
        }
    }

    private static func outcome(for error: Error) -> CockpitBoardStartOutcome {
        switch error {
        case BoardStartRefusal.causeMissing:
            .refused(BoardReopenCause.missingText)
        case BoardStartRefusal.alreadyBound:
            .alreadyRunning
        case let BoardStartRefusal.notReady(column):
            .refused(String(
                localized: "Das Issue steht in „\(column.rawValue)“, nicht in „Bereit“.",
                bundle: .main,
            ))
        case let BoardStartRefusal.openSubIssues(count):
            .refused(String(
                localized: "Eltern-Issue hat noch \(count) offene Sub-Issues; zuerst die Sub-Issues abarbeiten.",
                bundle: .main,
            ))
        default:
            .refused(error.localizedDescription)
        }
    }
}

/// Delegations the user's own "Starten" clicks wrote in this run, each with the request the click wrote.
/// Under the launch hold the delegation and report cycles take only these: a click is a single user
/// action, not resumed automatic work. Process-local on purpose: a file in the shared inbox cannot add
/// an ID, and one put there under a clicked ID is not the click's request (TC#36). The delegation
/// path's approval, STOP and project stop apply unchanged.
enum CockpitUserStartedDelegations {
    private static let clicks = Mutex<[String: (request: DelegationRequest, planned: Bool)]>([:])

    static func insert(_ request: DelegationRequest) {
        clicks.withLock { $0[request.id] = (request, false) }
    }

    static var all: Set<String> {
        clicks.withLock { Set($0.keys) }
    }

    /// Whether a click of this run wrote exactly this request, field by field. For `planning` only once:
    /// a click's request is planned a single time, the same file put into the inbox again is no second click.
    static func wrote(_ request: DelegationRequest, planning: Bool = false) -> Bool {
        clicks.withLock { clicks in
            guard let click = clicks[request.id], click.request == request, !(planning && click.planned) else {
                return false
            }
            clicks[request.id]?.planned = click.planned || planning
            return true
        }
    }

    /// The worker tiles these clicks started. Under the hold only their brief is typed: the click asked
    /// for that work, while every other queued input waits. Reads one small receipt per click.
    @MainActor
    static func workerSessions(inbox: DelegationInbox = .standard) -> Set<SessionID> {
        Set(all.compactMap { id in
            CockpitWorkerLinks.shared.worker(for: id) ?? inbox.externalReceipt(id: id)?.sessionID
                .flatMap(UUID.init(uuidString:)).map(SessionID.init(rawValue:))
        })
    }
}

/// `BoardDelegationStarting` over the delegation inbox: writes receipt and request like the MCP helper
/// and waits for the app to record the worker's session in the receipt.
struct CockpitBoardDelegations: BoardDelegationStarting {
    let inbox: DelegationInbox
    let folder: String
    let body: String
    var polls = 90
    var interval: Duration = .seconds(1)

    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    /// Stable per issue revision: a retry after a timeout finds its own receipt instead of a second
    /// request. After a successful start the revision changes and the binding blocks a repeat.
    static func delegationID(for item: BoardItem) -> String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in "\(item.reference.text)@\(item.revision)".utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        return "board-\(item.reference.number)-\(String(hash, radix: 16))"
    }

    static func task(for item: BoardItem, body: String) -> String {
        "Issue https://github.com/\(item.reference.repository)/issues/\(item.reference.number)\n\n\(body)"
    }

    /// The first attempt ID that is free or still this run's own open attempt: a pending or started
    /// attempt is reused, while a refusal (approval, project stop, stale) lets the next click submit anew
    /// once the cause is gone. A finished delegation is passed over as well, so an old worker never takes
    /// the binding of a new start (TC#41), and so is a receipt no click of this run wrote: the ID is
    /// predictable, and a file put under it is not the click's work (TC#36). Nil once `maxAttempts`
    /// IDs are used up.
    func attemptID(for item: BoardItem) -> String? {
        let base = Self.delegationID(for: item)
        return ([base] + (1 ... Self.maxAttempts).map { "\(base)-\($0)" }).first { id in
            inbox.externalReceipt(id: id).map(isOwnOpenAttempt) ?? true
        }
    }

    static let maxAttempts = 20

    private func isOwnOpenAttempt(_ receipt: ExternalDelegationReceipt) -> Bool {
        CockpitUserStartedDelegations.all.contains(receipt.id)
            && receipt.externalAgentID == CockpitBoardStart.agentID
            && ![.declined, .reported, .ended, .failedStart].contains(receipt.state)
    }

    /// Writes the click's own request. It is registered before the files exist: the app may take the
    /// request at once and asks whether a click wrote it (`CockpitBoardStart.isUnclicked`).
    private func submit(_ id: String, for item: BoardItem) throws {
        // Whole seconds: the inbox stores the time as ISO 8601, and the request read back must equal this one.
        var request = DelegationRequest(
            id: id, task: Self.task(for: item, body: body), provider: nil,
            reason: "Board \(item.reference.text)", workingDirectory: folder, processAncestors: [], sessionID: nil,
            createdAt: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)),
        )
        request.externalAgentID = CockpitBoardStart.agentID
        request.targetProject = folder
        request.goal = item.title
        request.taskClass = BoardComplexity.taskClass(of: item)
        request.contract = BoardBriefing.contract(ownedFiles: BoardBriefing.ownedFiles(in: body), body: body) // TC#344
        CockpitUserStartedDelegations.insert(request)
        try inbox.save(ExternalDelegationReceipt(request: request))
        try inbox.submit(request)
    }

    func startDelegation(for item: BoardItem) async throws -> BoardWorkBinding {
        guard let id = attemptID(for: item) else {
            throw Failure(errorDescription: String(localized: "Start abgelehnt.", bundle: .main))
        }
        // Reused only as this run's own attempt; a file that appeared under a free ID is overwritten.
        if inbox.externalReceipt(id: id) == nil || !CockpitUserStartedDelegations.all.contains(id) {
            try submit(id, for: item)
        }
        // Bounded by `polls` x `interval` (90 s): the app takes the inbox in its own loop.
        for _ in 0 ..< polls {
            if let receipt = inbox.externalReceipt(id: id) {
                if receipt.state == .declined {
                    throw Failure(errorDescription: receipt.reason ?? String(
                        localized: "Start abgelehnt.",
                        bundle: .main,
                    ))
                }
                if let session = receipt.sessionID, [.started, .reported, .ended].contains(receipt.state) {
                    return BoardWorkBinding(delegationID: id, sessionID: session)
                }
            }
            try await Task.sleep(for: interval)
        }
        throw Failure(errorDescription: String(
            localized: "Die Session ist noch nicht gestartet. Ein erneuter Klick wartet auf denselben Auftrag.",
            bundle: .main,
        ))
    }
}
