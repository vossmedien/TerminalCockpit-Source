import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation
import PersistenceAPI
import ReleaseChannelFeature

/// What the root view hands the history on the main actor: names, the observed lead handbacks and the
/// mirrored messages. Everything else (completions, receipts, Jev's log, release channels) is read off it.
struct CockpitHistoryTimelineInput: Sendable {
    struct Folder: Sendable, Equatable {
        var project: String
        var projectID: String
        var path: String
    }

    /// Project names by lowercased project UUID.
    var projectNames: [String: String] = [:]
    /// Session names by lowercased session UUID, for a task's title.
    var sessionNames: [String: String] = [:]
    var folders: [Folder] = []
    var handbacks: [LeadHandbackReceipt] = []
    var messages: [ActivityTimelineSources.Message] = []
    var completionStore: (any WorkerCompletionPersistence)?
    var jev: CockpitDecisionDesk?
}

/// The loaded history. It is a projection over existing records (Signal README, Entscheidung 2) and keeps
/// nothing on disk; the view refreshes it while it is visible.
@MainActor
@Observable
final class CockpitHistoryTimelineStore {
    static let shared = CockpitHistoryTimelineStore()
    /// How far back the bounded sources (Jev's log, releases) are read; completions and receipts are
    /// bounded by count instead.
    nonisolated static let horizon: TimeInterval = 30 * 24 * 3600

    /// A read younger than this is not repeated unless forced: the history view polls and the session
    /// column refreshes on every scope change, and both share this store.
    nonisolated static let minimumAge: TimeInterval = 20

    private(set) var timeline = ActivityTimeline(events: [])
    private(set) var loadedAt: Date?
    private(set) var isLoading = false
    /// Reads and builds the timeline; replaced in tests so they touch no host records.
    @ObservationIgnored private let load: @Sendable (CockpitHistoryTimelineInput, Date) async -> ActivityTimeline

    init(
        load: @escaping @Sendable (CockpitHistoryTimelineInput, Date) async -> ActivityTimeline = { input, now in
            await CockpitHistoryTimelineStore.timeline(input, now: now)
        },
    ) {
        self.load = load
    }

    /// Whether a refresh would read; the caller builds its main-actor input only then.
    func needsRefresh(force: Bool, now: Date = Date()) -> Bool {
        guard !isLoading else { return false }
        guard !force, let loadedAt else { return true }
        return now.timeIntervalSince(loadedAt) >= Self.minimumAge
    }

    /// Reads and builds the timeline off the main actor; only the result is assigned here.
    func refresh(_ input: CockpitHistoryTimelineInput) async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        let loaded = await load(input, Date())
        // An unchanged history is not reassigned, so its readers are not invalidated by a poll.
        if loaded != timeline {
            timeline = loaded
        }
        loadedAt = Date()
    }

    nonisolated static func timeline(_ input: CockpitHistoryTimelineInput, now: Date) async -> ActivityTimeline {
        let sources = await sources(input, now: now)
        return ActivityTimeline(events: sources.events.map(normalized))
    }

    /// Session IDs come as upper- or lowercase UUIDs depending on the record; the session filter compares
    /// them exactly, so every row carries the uppercase form `SessionID.rawValue.uuidString` prints.
    nonisolated static func normalized(_ event: ActivityTimelineEvent) -> ActivityTimelineEvent {
        var event = event
        event.sessionID = event.sessionID.map { $0.uppercased() }
        return event
    }

    nonisolated static func sources(_ input: CockpitHistoryTimelineInput, now: Date) async -> ActivityTimelineSources {
        let since = now.addingTimeInterval(-horizon)
        async let completions = (try? input.completionStore?
            .completions(WorkerCompletionQuery(since: since, limit: 200)).records)
            ?? []
        async let receipts = Task.detached(priority: .utility) {
            DelegationInbox.standard.recentReceipts(limit: 400)
        }.value
        async let jev = input.jev?.records(since: since) ?? []
        async let releases = (try? CockpitReleaseHistoryReader(folders: input.folders).releases(since: since)) ?? []
        let records = await completions, loaded = await receipts
        return await ActivityTimelineSources(
            completions: records,
            tasks: tasks(loaded, completions: records, input: input),
            leadDecisions: leadDecisions(input.handbacks, receipts: loaded, input: input),
            jevDecisions: jev, releases: releases, messages: input.messages,
        )
    }

    /// Receipts keep only their last update. Ceiling: a task's start is the worker's recorded start when its
    /// completion exists, otherwise the report time or the last update, so an open task moves up when its
    /// receipt changes.
    nonisolated static func tasks(
        _ receipts: [ExternalDelegationReceipt], completions: [WorkerCompletionRecord],
        input: CockpitHistoryTimelineInput,
    ) -> [ActivityTimelineSources.Task] {
        let started = Dictionary(
            completions.compactMap { record in record.startedAt.map { (record.id, $0) } },
            uniquingKeysWith: { first, _ in first },
        )
        return receipts.map { receipt in
            .init(
                receipt: receipt, project: project(receipt.projectID, path: receipt.workingDirectory, input: input),
                title: title(receipt, input: input),
                receivedAt: started[receipt.id] ?? receipt.report?.reportedAt ?? receipt.updatedAt,
            )
        }
    }

    /// The handback keeps its decisions without times. Ceiling: the newest decision takes the receipt's last
    /// update (the decision writes it), earlier ones follow the report a second apart, so their order holds.
    /// Open and settled handbacks both count; per delegation the newest report's decisions stand, so a
    /// decision row ("decision|<delegation>|<n>") exists once.
    nonisolated static func leadDecisions(
        _ handbacks: [LeadHandbackReceipt], receipts: [ExternalDelegationReceipt], input: CockpitHistoryTimelineInput,
    ) -> [ActivityTimelineSources.LeadDecision] {
        let updated = Dictionary(receipts.map { ($0.id, $0.updatedAt) }) { first, _ in first }
        let latest = Dictionary(handbacks.map { ($0.delegationID, $0) }) { $0.reportedAt >= $1.reportedAt ? $0 : $1 }
        return latest.values.sorted { $0.reportedAt < $1.reportedAt }.flatMap { handback in
            let last = handback.decisions.count - 1
            return handback.decisions.enumerated().map { index, decision -> ActivityTimelineSources.LeadDecision in
                let fallback = handback.reportedAt.addingTimeInterval(TimeInterval(index + 1))
                let at = index == last ? max(updated[handback.delegationID] ?? fallback, fallback) : fallback
                return ActivityTimelineSources.LeadDecision(
                    delegationID: handback.delegationID, sequence: index, decision: decision,
                    project: project(
                        handback.lead.identity.projectID.rawValue.uuidString,
                        path: handback.origin.workingDirectory, input: input,
                    ),
                    at: at, sessionID: handback.lead.identity.sessionID.rawValue.uuidString,
                )
            }
        }
    }

    /// The project by ID, else the registered folder holding `path` (the deepest one), else the folder name.
    nonisolated static func project(_ id: String?, path: String?, input: CockpitHistoryTimelineInput) -> String {
        if let id, let name = input.projectNames[id.lowercased()] {
            return name
        }
        guard let path, !path.isEmpty else { return String(localized: "Ohne Projekt", bundle: .main) }
        let inside = { (folder: String) in
            path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
        }
        if let folder = input.folders.filter({ inside($0.path) }).max(by: { $0.path.count < $1.path.count }) {
            return folder.project
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    nonisolated static func title(_ receipt: ExternalDelegationReceipt, input: CockpitHistoryTimelineInput) -> String {
        if let session = receipt.sessionID.flatMap({ input.sessionNames[$0.lowercased()] }), !session.isEmpty {
            return session
        }
        let goal = receipt.goal?.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !goal.isEmpty else {
            return String(localized: "Auftrag \(String(receipt.id.prefix(8)))", bundle: .main)
        }
        return goal.count > 90 ? String(goal.prefix(89)) + "…" : goal
    }
}

/// The release history port over each registered project's release channel. The channel keeps its current
/// candidate in full and older ones only as history events (at most `ReleaseChannelState.historyLimit`), so
/// an older candidate's branches are unknown and it joins no delegation.
struct CockpitReleaseHistoryReader: ActivityTimelineReleaseHistoryReading {
    let folders: [CockpitHistoryTimelineInput.Folder]

    func releases(since: Date?) async throws -> [ActivityTimelineReleaseRecord] {
        let folders = folders
        return await Task.detached(priority: .utility) {
            var seen = Set<String>()
            return folders.flatMap { folder -> [ActivityTimelineReleaseRecord] in
                guard let store = try? ReleaseChannelStore.locate(URL(fileURLWithPath: folder.path)), store.exists,
                      seen.insert(store.directory.path).inserted, let state = try? store.read() else { return [] }
                return Self.records(state, folder: folder).filter { since == nil || $0.at >= since ?? $0.at }
            }
        }.value
    }

    private static let candidateKinds: Set<String> = [
        "candidate.begin", "candidate.freeze", "candidate.build", "candidate.built", "candidate.deliver",
        "candidate.reject", "external-install.record",
    ]

    /// One record per candidate label: the current candidate from its state, older ones from their newest
    /// history event (`detail` starts with the label).
    static func records(
        _ state: ReleaseChannelState, folder: CockpitHistoryTimelineInput.Folder,
    ) -> [ActivityTimelineReleaseRecord] {
        var latest: [String: ReleaseChannelEvent] = [:]
        for event in state.history where candidateKinds.contains(event.kind) {
            guard let label = label(of: event) else { continue }
            if (latest[label]?.at ?? .distantPast) <= event.at {
                latest[label] = event
            }
        }
        var records = latest.compactMap { label, event -> ActivityTimelineReleaseRecord? in
            guard label != state.candidate?.label else { return nil }
            let phase = phase(ofEvent: event.kind)
            return .init(
                id: folder.projectID + "|" + label, label: String(localized: "Kandidat \(label)", bundle: .main),
                project: folder.project, at: event.at, phase: phase, branches: [], projectID: folder.projectID,
                reason: phase == .rejected ? reason(event.detail, label: label) : nil,
            )
        }
        if let candidate = state.candidate {
            let entries = Set(candidate.entryIDs)
            records.append(.init(
                id: folder.projectID + "|" + candidate.label,
                label: String(localized: "Kandidat \(candidate.label)", bundle: .main), project: folder.project,
                at: candidate.updatedAt, phase: phase(of: candidate.phase),
                branches: state.queue.filter { entries.contains($0.id) }.map(\.branch).sorted(),
                projectID: folder.projectID, reason: candidate.reason.flatMap { reason($0, label: candidate.label) },
            ))
        }
        return records
    }

    static func phase(ofEvent kind: String) -> ActivityTimelineReleaseRecord.Phase {
        switch kind {
        case "candidate.deliver", "external-install.record": .delivered
        case "candidate.reject": .rejected
        default: .open
        }
    }

    static func phase(of phase: ReleaseCandidate.Phase) -> ActivityTimelineReleaseRecord.Phase {
        switch phase {
        case .delivered: .delivered
        case .rejected: .rejected
        case .assembling, .frozen, .building, .built: .open
        }
    }

    /// The label a candidate event names first (`"1994: 4 Einträge"`, `"1994 @ <sha>"`).
    static func label(of event: ReleaseChannelEvent) -> String? {
        let first = event.detail.split(separator: " ").first.map(String.init) ?? ""
        let label = first.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
        return label.isEmpty ? nil : label
    }

    /// The rejection's reason without the label prefix; a log path stays out of the row.
    static func reason(_ detail: String, label: String) -> String? {
        var text = detail.hasPrefix(label) ? String(detail.dropFirst(label.count)) : detail
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: ": ").union(.whitespaces))
        if let log = text.range(of: ", Log ") {
            text = String(text[..<log.lowerBound])
        }
        return text.isEmpty ? nil : text
    }
}
