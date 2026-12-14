import CockpitInboxFeature
import Foundation
import Observation
import ProjectFeature
import ReleaseChannelFeature
import SessionInsightFeature

/// The palette's full-text search over the CLIs' session records (`SessionHistorySearch`): from
/// three characters and a short pause, in batches of about 150 ms off the main thread, newest
/// records first. A round ends at 20 more hits or after about 1.5 s; `searchFurther` continues it.
@MainActor @Observable
final class CockpitPaletteHistory {
    enum Phase: Equatable {
        case idle
        case searching
        /// Older records are not searched yet; `inspected` files so far. Ceiling: counted per batch,
        /// so a file continued in the next batch counts twice.
        case partial(inspected: Int)
        case complete
    }

    static let minimumQueryLength = 3
    static let hitsPerRound = 20

    private(set) var hits: [SessionHistoryHit] = []
    private(set) var phase = Phase.idle
    /// Older files beyond the listing ceiling: no batch reaches them, so even `.complete` is not total.
    private(set) var unreachableFiles = 0
    @ObservationIgnored private var query = ""
    @ObservationIgnored private var cursor: String?
    @ObservationIgnored private var listing: SessionHistoryListing?
    @ObservationIgnored private var inspected = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let search: SessionHistorySearch

    init(search: SessionHistorySearch = .standard()) {
        self.search = search
    }

    func update(query newQuery: String) {
        let trimmed = newQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != query else { return }
        cancel()
        query = trimmed
        hits = []
        cursor = nil
        listing = nil
        inspected = 0
        unreachableFiles = 0
        guard trimmed.count >= Self.minimumQueryLength else {
            phase = .idle
            return
        }
        phase = .searching
        start(after: .milliseconds(250))
    }

    func searchFurther() {
        guard case .partial = phase else { return }
        phase = .searching
        start(after: .zero)
    }

    /// Ends the running round; a batch already reading finishes within its budget and is dropped.
    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
    }

    private func start(after delay: Duration) {
        cancel()
        let round = generation
        task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.run(round)
        }
    }

    private func run(_ round: Int) async {
        let target = hits.count + Self.hitsPerRound
        let started = ContinuousClock.now
        while round == generation {
            let request = SessionHistoryRequest(
                query: query, cursor: cursor, limit: target - hits.count, timeBudget: .milliseconds(150),
            )
            let search = search, known = listing
            let (listing, page) = await Task.detached(priority: .userInitiated) {
                let listing = known ?? search.listing()
                return (listing, try? search.page(request, in: listing))
            }.value
            guard round == generation else { return }
            self.listing = listing
            unreachableFiles = listing.unreachableFiles
            hits += page?.hits ?? []
            cursor = page?.nextCursor
            inspected += page?.inspectedFiles ?? 0
            if cursor == nil {
                phase = .complete
            } else if hits.count >= target || ContinuousClock.now - started > .milliseconds(1500) {
                phase = .partial(inspected: inspected)
            } else {
                continue
            }
            task = nil
            return
        }
    }
}

/// What a history hit needs to know about a workspace session.
struct CockpitPaletteHistorySession: Equatable {
    let sessionID: UUID
    /// Claude's session or Codex's thread ID (`WorkspaceSession.threadID`).
    let nativeID: String?
    let name: String
    let project: String
}

enum CockpitPaletteHistoryTargets {
    private static let noProject = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// The workspace session holding the hit's native ID (open or closed), else the project whose
    /// folder holds the record. A hit in neither stays visible but cannot be opened.
    static func targets(
        for hits: [SessionHistoryHit], sessions: [CockpitPaletteHistorySession],
        projects: [CockpitPaletteProjectFacts],
    ) -> [CockpitPaletteTarget] {
        let byNativeID = Dictionary(
            sessions.compactMap { session in session.nativeID.map { ($0.lowercased(), session) } },
            uniquingKeysWith: { first, _ in first },
        )
        return hits.map { hit in
            let id = "history:\(hit.file):\(hit.offset)"
            let provider = hit.provider == .claude ? "Claude" : "Codex"
            let date = hit.date?.formatted(date: .abbreviated, time: .shortened)
            if let session = hit.nativeID.flatMap({ byNativeID[$0.lowercased()] }) {
                return CockpitPaletteTarget(
                    id: id, kind: .historySession, targetID: session.sessionID, title: title(hit),
                    detail: [session.name, session.project, provider, date].compactMap(\.self).joined(separator: " · "),
                    disabledReason: nil,
                )
            }
            let project = hit.workingDirectory.flatMap { folder in
                projects.filter { SessionHistoryScope.contains($0.path, folder) }.max { $0.path.count < $1.path.count }
            }
            let source = [provider, hit.nativeID.map { String($0.prefix(8)) }].compactMap(\.self).joined(separator: " ")
            let place = project?.name ?? hit.workingDirectory.map { URL(fileURLWithPath: $0).lastPathComponent }
            return CockpitPaletteTarget(
                id: id, kind: .historyProject, targetID: project?.projectID ?? noProject, title: title(hit),
                detail: [source, place, date].compactMap(\.self).joined(separator: " · "),
                disabledReason: project == nil
                    ? String(localized: "Kein Cockpit-Projekt für diesen Ordner", bundle: .main) : nil,
                opensThreadBrowser: hit.provider == .codex,
            )
        }
    }

    /// The snippet from shortly before the match, so the one-line row shows the match.
    static func title(_ hit: SessionHistoryHit) -> String {
        guard let offset = hit.matchOffset, offset > 30 else { return hit.snippet }
        return "…" + hit.snippet.dropFirst(offset - 24)
    }
}
