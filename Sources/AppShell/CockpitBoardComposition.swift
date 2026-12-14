import BoardFeature
import CompanionFeature
import CoreDomain
import Foundation
import GitHubBoardAdapter

/// Connects the overview to a valid board.json, including live configuration changes (TC#168).
/// The board file never contains the keychain token.
@MainActor
final class CockpitBoardComposition {
    static let shared = CockpitBoardComposition.configured()
    /// Same projectID, repositories and optional intakeRepository as the capture.
    struct FileContent: Decodable {
        var projectID: String
        var repositories: [String]
        var intakeRepository: String?
    }

    private let file: URL
    private let tokenFile: URL?
    private let source: CockpitBoardOverviewSource
    private let makeAdapter: @Sendable (GitHubBoardConfiguration) -> GitHubBoardAdapter
    /// The transport's rate limit readings: an empty limit is shown with its reset (TC#198).
    private let rateLimits: BoardRateLimitMeter
    private let now: () -> Date
    private var adapter: GitHubBoardAdapter? {
        didSet { adapterID = UUID() }
    }

    private var adapterID = UUID()
    /// Ignore pulse proofs until this adapter has published its own listing.
    var evidenceBoardID: UUID? {
        adapter != nil && adapter === publishedEvidenceAdapter ? adapterID : nil
    }

    private var publishedEvidenceAdapter: GitHubBoardAdapter?
    private var configuration: GitHubBoardConfiguration?
    /// `board.json` as last read, so only a changed content is judged and logged; nil for a missing file.
    private var seenFile: Data?
    private var reloading = false
    private var inFlight: Set<BoardIssueReference> = []
    /// A token recovery in flight: a concurrent pass's 401 (sent with the old token) waits for its outcome.
    private var recoveringToken = false
    /// Last ask of the `gh` login after a rejection; at most once per `cliRetryInterval`, not every pass.
    private var cliTokenAskedAt: Date?
    static let cliRetryInterval: TimeInterval = 300
    /// Rotation point of `syncEvidence` through the bound items (see `CockpitBoardEvidenceSync.itemsPerPass`).
    var evidenceCursor = 0

    /// The connected adapter for board writes from the overview (start); nil without a valid `board.json`.
    var connectedAdapter: GitHubBoardAdapter? {
        adapter
    }

    init(
        file: URL = OpenCodeSessionSupport.applicationSupport.appending(path: "board.json"),
        tokenFile: URL? = KeychainBoardTokenSource.defaultTokenFile,
        source: CockpitBoardOverviewSource = .shared,
        makeAdapter: @escaping @Sendable (GitHubBoardConfiguration) -> GitHubBoardAdapter = {
            GitHubBoardAdapter(configuration: $0, tokenSource: KeychainBoardTokenSource())
        },
        rateLimits: BoardRateLimitMeter = .shared,
        now: @escaping () -> Date = Date.init,
    ) {
        self.file = file
        self.tokenFile = tokenFile
        self.source = source
        self.makeAdapter = makeAdapter
        self.rateLimits = rateLimits
        self.now = now
    }

    /// Missing, unreadable or invalid files and an empty allowlist (ASF/Sixt and customer repositories
    /// are dropped by it) yield nil: the adapter is then not configured.
    nonisolated static func configuration(from data: Data) -> GitHubBoardConfiguration? {
        guard let content = try? JSONDecoder().decode(FileContent.self, from: data) else { return nil }
        let projectID = content.projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowlist = BoardRepositoryAllowlist(content.repositories)
        guard !projectID.isEmpty, content.repositories.contains(where: { allowlist.allows($0) }) else { return nil }
        return GitHubBoardConfiguration(projectID: projectID, allowlist: allowlist)
    }

    /// One pass of the 60 s slot: takes over a changed valid file, then publishes a real change only.
    /// Reason and limit: GitHub sends no push without a webhook and GraphQL has no conditional request,
    /// so the slot asks once per minute while the window's loop runs; an unchanged listing publishes nothing.
    func tick() async {
        await reload()
        guard let adapter else { return }
        do {
            try await read(adapter)
        } catch GitHubBoardError.unauthorized {
            await recoverRejectedToken(adapter)
        } catch GitHubBoardError.rateLimited {
            noteRateLimited()
        } catch {
            if !source.readFailed {
                CockpitOrchestrationLog.logger
                    .error("board read failed: \(String(describing: error), privacy: .public)")
            }
            source.noteReadFailure(tokenRejected: false)
        }
    }

    /// TC#95: retry with a newer private token file or the user's gh login (at most once per 5 min).
    /// Only a second 401 or no replacement marks the token invalid. Never logs the token.
    private func recoverRejectedToken(_ adapter: GitHubBoardAdapter) async {
        guard let file = tokenFile else { return noteTokenRejected(replaced: false) }
        guard !recoveringToken else { return }
        recoveringToken = true
        defer { recoveringToken = false }
        var origin = "newer token file"
        var replaced = await Task.detached { KeychainBoardTokenSource().replaceRejectedToken(from: file) }.value
        let askCLI = cliTokenAskedAt.map { Date().timeIntervalSince($0) >= Self.cliRetryInterval } ?? true
        if !replaced, askCLI, let configuration {
            cliTokenAskedAt = Date()
            origin = "gh login"
            replaced = await BoardCLIToken.adopt(configuration: configuration)
        }
        guard replaced else { return noteTokenRejected(replaced: false) }
        do {
            // The file may have changed meanwhile: the read goes to the board connected now.
            try await read(self.adapter ?? adapter)
            CockpitOrchestrationLog.logger.notice("board token rejected; replaced from \(origin, privacy: .public)")
        } catch GitHubBoardError.unauthorized {
            noteTokenRejected(replaced: true)
        } catch GitHubBoardError.rateLimited {
            noteRateLimited()
        } catch {
            CockpitOrchestrationLog.logger
                .error("board read after token replacement failed: \(String(describing: error), privacy: .public)")
            source.noteReadFailure(tokenRejected: false)
        }
    }

    /// TC#198: an empty GitHub rate limit shows with the reset of the refusing answer, logged once per spell.
    private func noteRateLimited() {
        let resetAt = rateLimits.resetAfterRefusal(now: now())
        if !source.rateLimited {
            CockpitOrchestrationLog.logger.error(
                "board read rate limited; reset \(resetAt?.ISO8601Format() ?? "unknown", privacy: .public)",
            )
        }
        source.noteRateLimited(resetAt: resetAt)
    }

    private func noteTokenRejected(replaced: Bool) {
        if !source.tokenRejected || replaced {
            CockpitOrchestrationLog.logger.error(
                "board token rejected; newer token file adopted: \(replaced, privacy: .public)",
            )
        }
        source.noteReadFailure(tokenRejected: true)
    }

    private func read(_ adapter: GitHubBoardAdapter) async throws {
        let changed = try await adapter.refreshIfChanged()
        // Replaced while the answer was on its way: the new adapter's own listing is the one to show.
        guard adapter === self.adapter else { return }
        if let items = changed {
            let collected = publishedEvidenceAdapter === adapter ? source.entries : []
            source.publish(Self.entries(items, collected: collected))
            publishedEvidenceAdapter = adapter
            CockpitBoardIntake.shared.noteListing(items)
        } else if source.readFailed {
            source.publish(source.entries)
        }
    }

    /// Pictures of "Noch kaputt" notes stay on this Mac (GitHub's REST API has no image upload for comments);
    /// the comment names the file only. They stay as long as the issue names them (no 7-day expiry).
    nonisolated static var verdictImages: CompanionImageInbox {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return CompanionImageInbox(
            directory: support.appending(path: "Terminal Cockpit/Board-Bilder", directoryHint: .isDirectory),
            keepFor: nil,
        )
    }

    /// Verdict from the Mac's buttons or the Companion; false when the board is not connected or the write failed.
    func submit(
        _ verdict: BoardUserVerdict, note: BoardVerdictNote?, for reference: BoardIssueReference,
        commandID: UUID = UUID(),
    ) async -> Bool {
        guard let adapter else { return false }
        // One verdict per issue at a time: a double tap must not write twice.
        guard inFlight.insert(reference).inserted else { return true }
        defer { inFlight.remove(reference) }
        do {
            try await Self.apply(
                verdict, note: note, for: reference, board: adapter, images: Self.verdictImages, commandID: commandID,
            )
            await tick()
            return true
        } catch {
            CockpitOrchestrationLog.logger.error("board verdict failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }
}

private extension CockpitBoardComposition {
    /// Adopt valid changes off the main actor, preserving renames and refused IDs.
    /// A missing or invalid file keeps the last board and logs once per change.
    func reload() async {
        guard !reloading else { return }
        reloading = true
        defer { reloading = false }
        let file = file
        let data = await Task.detached { try? Data(contentsOf: file) }.value
        guard data != seenFile else { return }
        seenFile = data
        guard let data, let next = Self.configuration(from: data) else {
            CockpitOrchestrationLog.logger.error("board.json missing or invalid; the last valid board stays")
            return
        }
        guard next != configuration else { return }
        if let adapter {
            self.adapter = await adapter.successor(for: next)
            let count = next.allowlist.repositories.count
            CockpitOrchestrationLog.logger.notice("board.json change adopted: \(count, privacy: .public) repositories")
        } else {
            await connect(next)
        }
        configuration = next
    }

    func connect(_ configuration: GitHubBoardConfiguration) async {
        if let tokenFile {
            _ = await Task.detached { KeychainBoardTokenSource().adoptTokenFileIfNeeded(at: tokenFile) }.value
        }
        adapter = makeAdapter(configuration)
        source.configure(
            reader: { [weak self] in try await self?.currentEntries() ?? [] },
            verdict: { [weak self] reference, verdict, note in
                guard let self else { return }
                Task { _ = await self.submit(verdict, note: note, for: reference) }
            },
        )
    }
}

extension CockpitBoardComposition {
    /// Carries the existing bounded slot's proof to the web projection only for the current board listing.
    func recordCollectedEvidence(
        _ evidence: BoardEvidence, for reference: BoardIssueReference,
        revision: String, from adapter: GitHubBoardAdapter,
    ) {
        guard adapter === self.adapter, publishedEvidenceAdapter === adapter,
              let index = source.entries.firstIndex(
                  where: { $0.item.reference == reference && $0.item.revision == revision },
              )
        else { return }
        var next = source.entries
        var collected = evidence
        if collected.deliveredIn == nil,
           collected.currentCandidate == next[index].evidence?.currentCandidate {
            collected.deliveredIn = next[index].evidence?.deliveredIn
            collected.deliveredAt = next[index].evidence?.deliveredAt
        }
        next[index].evidence = collected
        source.publishEvidence(next)
    }

    /// The listing of the connected board, read again when the adapter was replaced meanwhile.
    func currentEntries() async throws -> [BoardOverviewEntry] {
        while let adapter {
            let items = try await adapter.items()
            if adapter === self.adapter {
                let collected = publishedEvidenceAdapter === adapter ? source.entries : []
                publishedEvidenceAdapter = adapter
                return Self.entries(items, collected: collected)
            }
        }
        return []
    }

    func syncEvidence(
        items: [BoardItem],
        collector: any BoardEvidenceCollecting = CockpitBoardEvidenceCollector(),
    ) async {
        guard let adapter else { return }
        let decided = await Task.detached(priority: .utility) {
            CockpitBoardLeadDecisions.decidedTickets(CockpitBoardLeadDecisions.receipts(in: .standard))
        }.value
        evidenceCursor += await CockpitBoardEvidenceSync.run(
            items: items, cursor: evidenceCursor, board: adapter, collector: collector, decidedTickets: decided,
            onEvidence: { [weak self, adapter] reference, revision, evidence in
                await self?.recordCollectedEvidence(
                    evidence, for: reference, revision: revision, from: adapter,
                )
            },
        )
    }

    nonisolated static func discardUnsubmittedImages(_ files: [URL]) {
        for file in files {
            try? FileManager.default.removeItem(at: file)
        }
    }
}
