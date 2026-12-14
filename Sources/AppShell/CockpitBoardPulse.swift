import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ReleaseChannelFeature

/// TC#229: the lead pulse per board project, derived in the board slot from its own listing (no further GitHub
/// read) and the findings the existing watches already return: a lost worker (`CockpitBoardHousekeeping.fact`,
/// `BoardWorkerLoss`) and a stalled delegation (`stallReason`). It is written to `board-pulse.json` beside the
/// inbox for `cockpit_board_pulse`, and the lead watch's wakes carry its lines. No loop of its own: the slot's
/// 60 s pass calls it. Threshold: `board.pulse.thresholdMinutes` (also a start argument), default 2 h.
@MainActor
final class CockpitBoardPulse {
    static let shared = CockpitBoardPulse()
    /// Ceiling: receipts read per pass for the watches' findings, one local file each.
    nonisolated static let receiptsPerPass = 40
    /// Delivery proof is local but includes Git ancestry. Rotate a small batch instead of probing every delivered
    /// ticket on each board minute; a changed delivered revision invalidates the remembered answer.
    nonisolated static let deliveryProofsPerPass = 4

    /// Evidence edits do not necessarily change the contract revision. Include both facts the collector reads.
    struct WorkflowProof: Hashable {
        let contract: String
        let visibleCandidate: String?
        let stagesProven: Bool

        init(_ row: WorkflowTaskProjection) {
            contract = row.contractRevision
            visibleCandidate = CockpitBoardDelegationFacts.visibleCandidate(row)
            stagesProven = CockpitBoardDelegationFacts.stagesProven(row: row)
        }
    }

    struct DeliveryProofKey: Hashable {
        var boardID: UUID
        var reference: BoardIssueReference
        var itemRevision: String
        var binding: String?
        var session: String?
        var worker: WorkerProof?
        var workflow: WorkflowProof?
        var verdicts: [String]
        var candidate: String?
        var recordedDelivery: String?
        var deliveredRevision: String
    }

    enum DeliveryProof {
        case delivered(BoardEvidence)
        case absent(until: Date)
    }

    /// The last pass's lines per repository (lowercased), for the lead watch's wake in the same slot.
    private(set) var lines: [String: [BoardPulseLine]] = [:]
    /// Suppress redundant disk writes when project pulse lines are unchanged within the refresh window.
    private static let unchangedRefreshInterval: TimeInterval = 5 * 60
    private var lastWrittenProjects: [File.Project]?
    private var lastWrittenAt: Date?
    private(set) var deliveryProofRevision = 0
    private(set) var deliveryProofs: [DeliveryProofKey: DeliveryProof] = [:]

    private var deliveryProofCursor = 0

    /// The file the helper reads; its copy of this contract is `BoardPulseFile` in the memory server, both sides
    /// pin the same JSON in their tests.
    struct File: Codable, Equatable {
        struct Project: Codable, Equatable {
            var projectID: String
            var folder: String
            var repository: String
            var lines: [String]
        }

        var generatedAt: Date
        var projects: [Project]
    }

    static func file(of inbox: DelegationInbox) -> URL {
        inbox.directory.deletingLastPathComponent()
            .appending(path: "BoardPulse", directoryHint: .isDirectory).appending(path: "board-pulse.json")
    }

    static func threshold(_ defaults: UserDefaults = .cockpit) -> TimeInterval {
        BoardPulse.threshold(minutes: defaults.double(forKey: BoardPulse.thresholdKey))
    }

    func lines(for repository: String) -> [BoardPulseLine] {
        lines[repository.lowercased()] ?? []
    }

    /// The lead watch's wake and notice lines (TC#229): each waiting ticket with its next command.
    func wakeLines(_ waiting: [BoardItem], repository: String, now: Date) -> [BoardPulseLine] {
        BoardPulse.wakeLines(waiting: waiting, pulse: lines(for: repository), now: now)
    }

    func update(
        items: [BoardItem], projects: [CockpitBoardProject], live: Set<String>, signals: [BoardPulseSignal],
        now: Date, threshold: TimeInterval, acceptanceReservations: [BoardLeadReservation] = [],
        confirmedDeliveries: [BoardIssueReference: String] = [:],
    ) -> File {
        var next: [String: [BoardPulseLine]] = [:]
        let entries = projects.map { entry in
            let found = BoardPulse.lines(
                items, repository: entry.repository, aliases: entry.aliases, live: live, signals: signals, now: now,
                threshold: threshold, acceptanceReservations: acceptanceReservations,
                confirmedDeliveries: confirmedDeliveries,
            )
            next[entry.repository.lowercased()] = found
            return File.Project(
                projectID: entry.project.id.rawValue.uuidString.lowercased(), folder: entry.project.canonicalPath,
                repository: entry.repository, lines: found.map(\.text),
            )
        }
        if lines != next {
            lines = next
        }
        return File(generatedAt: now, projects: entries)
    }

    func shouldWrite(_ file: File, at now: Date) -> Bool {
        guard let lastProjects = lastWrittenProjects, let lastAt = lastWrittenAt,
              lastProjects == file.projects, now >= lastAt,
              now.timeIntervalSince(lastAt) < Self.unchangedRefreshInterval else {
            return true
        }
        return false
    }

    func noteWritten(_ file: File, at now: Date) {
        lastWrittenProjects = file.projects
        lastWrittenAt = now
    }

    nonisolated static func write(_ file: File, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(file).write(to: url, options: .atomic)
    }
}

extension CockpitBoardPulse {
    /// Only asks the existing collector for open implemented tickets in projects that already have a delivered
    /// release-channel candidate. The cache contains both answers, so a stable candidate is not rechecked every
    /// minute; the candidate's delivered revision is part of the key and makes a later delivery retry safely.
    func confirmedDeliveries(
        _ items: [BoardItem], projects: [CockpitBoardProject], reservations: [BoardLeadReservation],
        boardID: UUID, inbox: DelegationInbox = .standard,
    ) async -> [BoardIssueReference: String] {
        let open = items.filter {
            $0.column == .umgesetzt && !$0.isClosed && ($0.blockReason == nil || BoardJourneyPending.isOnlyReason($0))
        }
        let deliveredProjects = await deliveredRevisions(for: open, projects: projects)
        guard !deliveredProjects.isEmpty else {
            await refreshProofs([], inbox: inbox)
            return [:]
        }

        let candidates = open.compactMap { item -> (BoardItem, String)? in
            guard let project = projects.first(where: { entry in
                ([entry.repository] + entry.aliases).contains {
                    $0.caseInsensitiveCompare(item.reference.repository) == .orderedSame
                }
            }), let deliveredRevision = deliveredProjects[project.project.id],
            !BoardPulse.hasAcceptanceReservation(
                item, reservations: reservations, aliases: [project.repository] + project.aliases,
            )
            else { return nil }
            return (item, deliveredRevision)
        }
        let eligible = await eligibleProofs(candidates, boardID: boardID, inbox: inbox)
        await refreshProofs(eligible, inbox: inbox)
        return cachedDeliveries(boardID: boardID)
    }

    private func eligibleProofs(
        _ candidates: [(BoardItem, String)], boardID: UUID, inbox: DelegationInbox,
    ) async -> [(BoardItem, DeliveryProofKey)] {
        guard !candidates.isEmpty else { return [] }
        let rows = CockpitBoardEvidenceContext.shared.snapshot.rows
        return await Task.detached(priority: .utility) {
            let verdicts = VerdictIndex(CockpitBoardLeadDecisions.receipts(in: inbox))
            let workers = await Self.workerProofs(candidates.compactMap(\.0.binding), inbox: inbox)
            let sessions = Dictionary(grouping: rows) { $0.owner?.sessionID.rawValue.uuidString.lowercased() }
            return candidates.compactMap { item, deliveredRevision -> (BoardItem, DeliveryProofKey)? in
                let worker = item.binding.flatMap { workers[$0.delegationID] }
                guard worker?.session == item.binding?.sessionID.lowercased() else { return nil }
                let row = item.binding.flatMap {
                    CockpitBoardDelegationFacts.row(for: $0, in: sessions[$0.sessionID.lowercased()] ?? [])
                }
                return (item, DeliveryProofKey(
                    boardID: boardID, reference: item.reference, itemRevision: item.revision,
                    binding: item.binding?.delegationID, session: item.binding?.sessionID, worker: worker,
                    workflow: row.map(WorkflowProof.init), verdicts: verdicts.ids(for: item),
                    candidate: item.candidate, recordedDelivery: item.deliveredIn, deliveredRevision: deliveredRevision,
                ))
            }.sorted { $0.0.reference.text < $1.0.reference.text }
        }.value
    }

    private func refreshProofs(
        _ eligible: [(BoardItem, DeliveryProofKey)], inbox: DelegationInbox,
    ) async {
        let keys = Set(eligible.map(\.1))
        let now = Date()
        let retained = deliveryProofs.filter { key, proof in
            guard keys.contains(key) else { return false }
            if case let .absent(until) = proof {
                return now < until
            }
            return true
        }
        if retained.count != deliveryProofs.count {
            if deliveryProofs.contains(where: { key, proof in
                guard case .delivered = proof else { return false }
                return !keys.contains(key)
            }) {
                deliveryProofRevision &+= 1
            }
            deliveryProofs = retained
        }
        let positions = Self.nextProofs(
            missing: eligible.map { deliveryProofs[$0.1] == nil }, cursor: &deliveryProofCursor,
        )
        for index in positions {
            let (item, key) = eligible[index]
            let revision = key.deliveredRevision
            let collector = CockpitBoardEvidenceCollector(inbox: inbox, pulseDelivery: revision)
            let evidence = await collector.evidence(for: item)
            if CockpitBoardEvidenceSync.isComplete(evidence),
               let confirmed = evidence.deliveredIn, confirmed == revision || confirmed == key.recordedDelivery {
                deliveryProofs[key] = .delivered(evidence)
                deliveryProofRevision &+= 1
            } else {
                deliveryProofs[key] = .absent(until: now.addingTimeInterval(10 * 60))
            }
        }
    }

    /// Rotate over the stable list. A shrinking list of misses skipped half the tickets on cache expiry.
    nonisolated static func nextProofs(missing: [Bool], cursor: inout Int) -> [Int] {
        var result: [Int] = []
        for _ in missing {
            let index = cursor % missing.count
            cursor = (index + 1) % missing.count
            if missing[index] {
                result.append(index)
            }
            if result.count == deliveryProofsPerPass {
                break
            }
        }
        return result
    }

    private func deliveredRevisions(
        for open: [BoardItem], projects: [CockpitBoardProject],
    ) async -> [ProjectID: String] {
        let names = Set(open.map { $0.reference.repository.lowercased() })
        let projectInputs = projects.filter { entry in
            ([entry.repository] + entry.aliases).contains { names.contains($0.lowercased()) }
        }.map { (id: $0.project.id, name: $0.project.name, path: $0.project.canonicalPath) }
        return await Task.detached(priority: .utility) { () -> [ProjectID: String] in
            var revisions: [ProjectID: String] = [:]
            let known = CockpitReleaseQueueWatch.deliveries()
            for channel in CockpitReleaseQueueWatch.channels(projectInputs) {
                let delivery = channel.state.candidate?.phase == .delivered
                    ? ReleaseUndeliveredCommits.delivered(channel.state) : known[channel.key]
                guard let revision = delivery?.installedRevision,
                      CockpitBoardDelegationFacts.isCommit(revision) else { continue }
                revisions[channel.project] = revision
            }
            return revisions
        }.value
    }

    private func cachedDeliveries(boardID: UUID) -> [BoardIssueReference: String] {
        deliveryProofs.reduce(into: [:]) { result, entry in
            if entry.key.boardID == boardID, case .delivered = entry.value {
                result[entry.key.reference] = String(entry.key.deliveredRevision.prefix(12))
            }
        }
    }
}
