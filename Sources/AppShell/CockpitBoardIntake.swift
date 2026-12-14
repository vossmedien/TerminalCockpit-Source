import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import GitHubBoardAdapter
import Observation

/// What the user sees after a capture; contains no issue text (privacy), only references and reasons.
enum CockpitBoardIntakeResult: Equatable {
    case created(BoardIssueReference, maskedSecrets: Bool)
    case commented(BoardIssueReference)
    case reopened(BoardIssueReference)
    /// The issue exists but could not be put on the board; a retry would create a second one.
    case createdNotOnBoard(number: Int)
    case notConnected
    case refused(BoardIntakeRefusal)
    case failed
}

/// Capture of a task for the GitHub board (plan §5.1), shared by the Mac sheet and the iPhone command
/// `captureTask`: both end in `BoardIntakeService`. It reads `board.json` like `CockpitBoardComposition`
/// (optional key `intakeRepository`, default `vossmedien/eingang`; a changed valid file takes effect with
/// the next `prepare`, TC#168) and builds its own adapter. Successful writes shorten the composition's
/// listing interval. Also the wake for new intake issues (plan §5.2):
/// the composition's 60 s slot hands every listing to `noteListing`.
@MainActor
@Observable
final class CockpitBoardIntake {
    static let shared = CockpitBoardIntake()
    nonisolated static let defaultIntakeRepository = "vossmedien/eingang"

    /// Project repositories the sheet offers (the intake repository is the "automatisch" choice).
    private(set) var projectRepositories: [String] = []
    /// Issues that arrived in „Eingang“ and wait for the intake agent; change-only.
    private(set) var waitingIntake: [BoardIssueReference] = []
    /// When the last automatic intake pass was submitted (#32); the web feed shows it.
    private(set) var lastIntakeRunAt: Date?
    @ObservationIgnored private var intakeRepository = CockpitBoardIntake.defaultIntakeRepository
    @ObservationIgnored private var service: BoardIntakeService?
    @ObservationIgnored private var adapter: GitHubBoardAdapter?
    /// `board.json` as last adopted; only another valid content is adopted again.
    @ObservationIgnored private var seenFile: Data?
    @ObservationIgnored private var preparing: Task<Void, Never>?
    @ObservationIgnored private var lastListing: [BoardItem]?
    @ObservationIgnored private var allowlist: BoardRepositoryAllowlist?
    @ObservationIgnored private var runLedger: CockpitBoardIntakeRun.Ledger?
    @ObservationIgnored private var passInFlight = false
    @ObservationIgnored private var missingFolderLogged = false
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let inbox: DelegationInbox
    @ObservationIgnored private let composition: CockpitBoardComposition
    @ObservationIgnored private let makeAdapter: (GitHubBoardConfiguration) -> GitHubBoardAdapter
    /// The board the reported exits are written to; nil: this intake's own adapter.
    @ObservationIgnored private let board: (any BoardPort)?

    init(
        file: URL = OpenCodeSessionSupport.applicationSupport.appending(path: "board.json"),
        inbox: DelegationInbox = .standard, board: (any BoardPort)? = nil,
        composition: CockpitBoardComposition = .shared,
        makeAdapter: @escaping (GitHubBoardConfiguration) -> GitHubBoardAdapter = {
            GitHubBoardAdapter(configuration: $0, tokenSource: KeychainBoardTokenSource())
        },
    ) {
        self.file = file
        self.inbox = inbox
        self.board = board
        self.composition = composition
        self.makeAdapter = makeAdapter
    }

    private var ledgerFile: URL {
        file.deletingLastPathComponent().appending(path: "board-intake-runs.json")
    }

    var isConnected: Bool {
        service != nil
    }

    /// Takes over `board.json`: at first use and whenever its content changed (slot, capture, sheet). A missing
    /// or invalid file keeps the last valid state (`CockpitBoardComposition` logs it); callers in parallel
    /// share one read.
    func prepare() async {
        if let preparing {
            return await preparing.value
        }
        let task = Task { await reload() }
        preparing = task
        await task.value
        preparing = nil
    }

    private func reload() async {
        let file = file
        let data = await Task.detached { try? Data(contentsOf: file) }.value
        guard let data, data != seenFile, let content = try? JSONDecoder().decode(
            CockpitBoardComposition.FileContent.self,
            from: data,
        ),
            let configuration = CockpitBoardComposition.configuration(from: data) else { return }
        seenFile = data
        let intake = content.intakeRepository ?? Self.defaultIntakeRepository
        let allowed = Set(content.repositories + [intake]).filter { configuration.allowlist.allows($0) }
        let connects = allowed.contains { $0.lowercased() == intake.lowercased() }
        let projects = connects ? allowed.filter { $0.lowercased() != intake.lowercased() }.sorted() : []
        if projects != projectRepositories {
            projectRepositories = projects
        }
        guard connects else {
            // A valid list without the intake repository revokes the capture.
            service = nil
            allowlist = nil
            return
        }
        intakeRepository = intake
        allowlist = configuration.allowlist
        let board = if let adapter {
            adapter.configuration == configuration ? adapter : await adapter.successor(for: configuration)
        } else {
            makeAdapter(configuration)
        }
        adapter = board
        service = BoardIntakeService(
            board: reportingWrites(on: board), intakeRepository: intake, allowedRepositories: allowed,
        )
    }

    func capture(text: String, repository: String?, source: BoardIntakeSource) async -> CockpitBoardIntakeResult {
        await prepare()
        guard let service else { return .notConnected }
        do {
            switch try await service.capture(text: text, repository: repository, source: source) {
            case let .created(reference, masked): return .created(reference, maskedSecrets: masked)
            case let .commented(reference): return .commented(reference)
            case let .reopened(reference): return .reopened(reference)
            }
        } catch let refusal as BoardIntakeRefusal {
            return .refused(refusal)
        } catch let GitHubBoardError.issueNotOnBoard(number) {
            return .createdNotOnBoard(number: number)
        } catch {
            // Reason only, never the text: the error types carry no issue content.
            CockpitOrchestrationLog.logger.error("board intake failed: \(String(describing: error), privacy: .public)")
            return .failed
        }
    }

    /// The 60 s board slot hands over each changed listing. New issues in „Eingang“ since the last one
    /// wake the inbox pass; the first listing after launch wakes nothing. The intake pass itself starts
    /// from the slot (`runPass`, #32).
    func noteListing(_ items: [BoardItem]) {
        defer { lastListing = items }
        let waiting = items.filter { $0.column == .eingang }.map(\.reference)
        if waiting != waitingIntake {
            waitingIntake = waiting
        }
        guard let previous = lastListing else { return }
        let fresh = BoardIntake.newIntakeItems(previous: previous, current: items)
        guard !fresh.isEmpty else { return }
        CockpitOrchestrationLog.logger.notice("board intake: \(fresh.count, privacy: .public) new issue(s) in Eingang")
        CockpitInboxWake.shared.signal()
    }

    /// One automatic intake pass (#32) for what waits in „Eingang“: one delegation per batch, each issue
    /// once (again only after `CockpitBoardIntakeRun.retryAfter`), never one from outside the allowlist.
    /// The caller checks global STOP and the launch hold; the delegation path checks them again.
    /// `wake` queues a reported lead decision for its project's lead (TC#175); false keeps it for the next slot.
    func runPass(
        items: [BoardItem], folders: [String], now: Date = Date(),
        isFolderStopped: (String) -> Bool = { _ in false },
        wake: ((BoardIntakeLeadDecision) async -> Bool)? = nil,
    ) async {
        await prepare()
        guard let allowlist, !passInFlight else { return }
        passInFlight = true
        defer { passInFlight = false }
        let file = ledgerFile
        var ledger = await currentLedger(file)
        if let wake {
            ledger = await handLeadEvents(ledger, items: items, now: now, file: file, wake: wake)
        }
        runLedger = ledger
        if lastIntakeRunAt != ledger.lastRunAt {
            lastIntakeRunAt = ledger.lastRunAt
        }
        guard let (batch, folder) = await nextRunnableBatch(
            items: items, ledger: ledger, now: now, allowlist: allowlist,
            folders: folders, isFolderStopped: isFolderStopped,
        ), let id = CockpitBoardIntakeRun.attemptID(for: batch, inbox: inbox) else { return }
        let request = CockpitBoardIntakeRun.request(for: batch, id: id, folder: folder, now: now)
        do {
            try CockpitBoardIntakeRun.submit(request, inbox: inbox)
            ledger = CockpitBoardIntakeRun.recording(batch, in: ledger, waiting: items, now: now, passID: request.id)
            try CockpitBoardIntakeRun.save(ledger, to: file)
            CockpitOrchestrationLog.logger.notice(
                "board intake pass \(request.id, privacy: .public): \(batch.count, privacy: .public) issue(s)",
            )
        } catch {
            CockpitOrchestrationLog.logger
                .error("board intake pass failed: \(String(describing: error), privacy: .public)")
        }
        runLedger = ledger
        if lastIntakeRunAt != ledger.lastRunAt {
            lastIntakeRunAt = ledger.lastRunAt
        }
    }

    /// The folder of the batch's project, so its lead takes the report; else the intake role's (logged once).
    private func passFolder(for repository: String, folders: [String]) async -> String? {
        let aliases = await adapter?.knownNames(of: repository) ?? []
        let folder = CockpitBoardIntakeRun.folder(
            for: repository, aliases: aliases, intakeRepository: intakeRepository, folders: folders,
        )
        if folder == nil, !missingFolderLogged {
            missingFolderLogged = true
            CockpitOrchestrationLog.logger.error("board intake pass: no registered folder for the intake role")
        }
        return folder
    }

    private func currentLedger(_ file: URL) async -> CockpitBoardIntakeRun.Ledger {
        if let runLedger {
            return runLedger
        }
        return await Task.detached { CockpitBoardIntakeRun.load(file) }.value
    }

    /// The ledger after waking the leads of reported passes; saved only when it changed.
    private func handLeadEvents(
        _ ledger: CockpitBoardIntakeRun.Ledger, items: [BoardItem], now: Date, file: URL,
        wake: (BoardIntakeLeadDecision) async -> Bool,
    ) async -> CockpitBoardIntakeRun.Ledger {
        guard !ledger.passes.isEmpty else { return ledger }
        let port: (any BoardPort)? = board ?? adapter
        let next = await CockpitBoardIntakeLeadEvents.step(
            ledger, items: items, now: now, intakeRepository: intakeRepository, receipt: inbox.externalReceipt(id:),
            apply: port.map { applyExit(on: $0) },
            wake: wake,
        )
        guard next != ledger else { return ledger }
        do {
            try CockpitBoardIntakeRun.save(next, to: file)
        } catch {
            CockpitOrchestrationLog.logger.error("board intake ledger: \(String(describing: error), privacy: .public)")
        }
        return next
    }
}

private extension CockpitBoardIntake {
    func nextRunnableBatch(
        items: [BoardItem], ledger: CockpitBoardIntakeRun.Ledger, now: Date,
        allowlist: BoardRepositoryAllowlist, folders: [String], isFolderStopped: (String) -> Bool,
    ) async -> ([BoardItem], String)? {
        var skipped = Set<String>()
        while true {
            let batch = CockpitBoardIntakeRun.batch(
                items, ledger: ledger, now: now,
                allows: { allowlist.allows($0) && !skipped.contains($0.lowercased()) },
                receipt: inbox.externalReceipt(id:),
            )
            guard !batch.isEmpty else { return nil }
            let repository = batch[0].reference.repository
            guard let folder = await passFolder(for: repository, folders: folders) else { return nil }
            if isFolderStopped(folder) {
                skipped.insert(repository.lowercased())
                CockpitOrchestrationLog.logger.notice(
                    "board intake pass skipped (\(repository, privacy: .public)): Projektstopp aktiv",
                )
                continue
            }
            return (batch, folder)
        }
    }

    func applyExit(on board: some BoardPort) -> (BoardIssueReference, BoardColumn) async -> Bool {
        let board = reportingWrites(on: board)
        let allows = allowlist?.allows
        return { reference, column in
            // Never a status outside the allowlist; nothing to write there.
            guard allows?(reference.repository) == true else { return true }
            return await CockpitBoardIntakeRun.write(column, to: reference, on: board)
        }
    }

    func reportingWrites<Board: BoardPort>(on board: Board) -> IntakeWriteReportingBoard<Board> {
        IntakeWriteReportingBoard(base: board) { [weak self] in
            guard let listing = self?.composition.connectedAdapter,
                  listing !== (board as? GitHubBoardAdapter) else { return }
            await listing.noteOwnWrite()
        }
    }
}
