import CoreDomain
import Foundation
import MacIntegration
import Observation
import OrchestrationFeature

/// Worker links, delegations awaiting approval and inputs waiting for a session to be ready,
/// kept across restarts.
@MainActor
@Observable
final class CockpitWorkerLinks {
    static let shared = CockpitWorkerLinks(store: .standard)
    static let key = "cockpit.sessions.worker-links"

    private(set) var links: [SessionID: WorkerLink] = [:]
    /// Workers of external delegations, which have no parent session (TC#125). Kept apart from `links`:
    /// nothing that reads `links` (end reports, stop scope, writer claims, closes) sees them.
    @ObservationIgnored private(set) var externalLinks: [SessionID: ExternalWorkerLink] = [:]
    static let externalKey = "cockpit.sessions.external-worker-links"
    /// Worker tile per delegation as last indexed; `worker(for:)` trusts an entry only while `links` agrees.
    @ObservationIgnored var delegationIndex: [String: SessionID] = [:]
    /// Classes of launched workers, known before their link or record binds. Ceiling: a few bytes per worker
    /// until the app quits; the persisted class lives on the link or the orchestrator record.
    var launchClasses: [SessionID: DelegationTaskClass] = [:]

    private(set) var approvals: [PendingDelegation] = []
    /// Texts typed into a session once its input is ready, in order.
    var inputs: [SessionID: [String]] {
        queuedInputs.mapValues { $0.map(\.text) }
    }

    var queuedInputs: [SessionID: [CockpitQueuedInput]] = [:]
    @ObservationIgnored var deliveringInputs = Set<SessionID>()
    @ObservationIgnored var lastInputAt: [SessionID: Date] = [:]
    /// The first durable direct user dispatch may bypass the generic relay delay once. A waiting
    /// receipt retains this in-memory marker so unavailable native leases use the normal backoff.
    @ObservationIgnored var directInputInitialAttempts = Set<String>()
    /// Codex tiles whose first input was typed but whose thread does not exist yet. The input stays
    /// queued, and saved, until the thread binds. After restart its unjournaled delivery is uncertain;
    /// recovery retains it in the native journal instead of typing the brief again.
    @ObservationIgnored var awaitingThread: [SessionID: Date] = [:]
    /// No thread after this long (another tile took it, or Codex never made one): the typed input
    /// counts as delivered, so the inputs behind it (its goal) are not held for ever.
    static let threadWait: TimeInterval = 5 * 60
    @ObservationIgnored private let defaults: UserDefaults
    /// The document lives in the app's own support folder instead of the user defaults, which refuse
    /// 4 MB and more; nil keeps it in `defaults` (tests, older builds).
    @ObservationIgnored private let store: CockpitStateStore?
    /// The bytes last written, so an unchanged document is not rewritten on every queue action.
    @ObservationIgnored private var lastWritten: Data?
    /// False while the stored document could not be read or written: a temporary fault must not
    /// become a permanent, empty document.
    @ObservationIgnored private var storeWritable = true
    @ObservationIgnored private var externalWritable = true

    private typealias Stored = CockpitWorkerLinksStorage.Stored

    init(defaults: UserDefaults = .cockpit, store: CockpitStateStore? = nil) {
        self.defaults = defaults
        self.store = store
        let legacy = defaults.data(forKey: Self.key)
        let migrated: (data: Data?, writable: Bool) =
            store.map { CockpitWorkerLinksStorage.migrate($0, key: Self.key, legacy: legacy, defaults: defaults) }
                ?? (legacy, false)
        storeWritable = store == nil ? true : migrated.writable
        lastWritten = store == nil ? nil : migrated.data
        let stored = migrated.data.flatMap { try? JSONDecoder().decode(Stored.self, from: $0) } ?? Stored()
        links = Self.keyed(stored.links)
        let external = ExternalWorkerLink.load(key: Self.externalKey, store: store, defaults: defaults)
        (externalLinks, externalWritable) = (Self.keyed(external.links), external.writable)
        syncLocalPlacements(defaults: defaults)
        approvals = stored.approvals
        if let entries = stored.queuedInputs {
            queuedInputs = Self.keyed(entries).mapValues { $0.map { Self.recoveringPersistedInput($0) } }
        } else {
            queuedInputs = Self.keyed(Dictionary(uniqueKeysWithValues: stored.inputs.map { session, texts in
                (session, texts.enumerated().map { position, text in
                    CockpitQueuedInput(
                        id: CockpitQueuedInput.legacyID(session: session, position: position, text: text),
                        text: text, sender: .user, legacyDeliveryUncertain: true,
                    )
                })
            }))
            for (key, senders) in stored.senders ?? [:] {
                guard let uuid = UUID(uuidString: key) else { continue }
                let session = SessionID(rawValue: uuid)
                queuedInputs[session] = queuedInputs[session]?.map {
                    CockpitQueuedInput(
                        id: $0.id, text: $0.text, sender: senders[$0.text] ?? .user, legacyDeliveryUncertain: true,
                    )
                }
            }
            for (session, entries) in queuedInputs {
                for entry in entries {
                    CockpitInstructionReceipts.noteUnknown(entry.text, in: session, defaults: defaults)
                }
            }
        }
    }

    func link(_ worker: SessionID, _ link: WorkerLink) {
        links[worker] = link
        save()
    }

    /// Records an external delegation's worker; its report keeps the receipt's one acceptor (TC#64).
    func linkExternal(_ worker: SessionID, _ link: ExternalWorkerLink) {
        externalLinks[worker] = link
        saveExternal()
    }

    /// The external link of this tile, only for the delegation named.
    func externalLink(of worker: SessionID, delegation: String) -> ExternalWorkerLink? {
        externalLinks[worker].flatMap { $0.delegationID == delegation ? $0 : nil }
    }

    /// In the app's state file like the parent links; an unreadable document is never overwritten.
    private func saveExternal() {
        syncLocalPlacements(defaults: defaults)
        guard externalWritable else { return }
        let stored = Dictionary(uniqueKeysWithValues: externalLinks.map { ($0.key.rawValue.uuidString, $0.value) })
        ExternalWorkerLink.save(stored, key: Self.externalKey, store: store, defaults: defaults)
    }

    /// A reported worker is done: inputs still waiting for it (e.g. its goal) are dropped. The user's
    /// own instructions stay (`CockpitInstructionReceipts`): a worker reports during its last turn,
    /// just when an instruction from the iPhone waits for it, and it went without a trace.
    func markReported(_ worker: SessionID) {
        links[worker]?.reported = true
        let kept = (queuedInputs[worker] ?? []).filter {
            if $0.legacyDeliveryUncertain {
                return true
            }
            if let intentID = $0.nativeIntentID {
                return NativeInstructionJournal.shared.records[intentID]?.receipt.phase == .waiting
            }
            return $0.sender == .user
                && CockpitInstructionReceipts.isWaiting($0.text, in: worker, defaults: defaults)
        }
        queuedInputs[worker] = kept.isEmpty ? nil : kept
        save()
    }

    /// Records how the delegation ended; its one message is then queued by the caller.
    func finish(_ worker: SessionID, outcome: DelegationOutcome) {
        links[worker]?.outcome = outcome
        links[worker]?.reportedAt = Date()
        markReported(worker)
    }

    /// A worker started again in a new tile keeps its delegation and its waiting inputs, the user's
    /// with their receipts.
    func move(_ worker: SessionID, to tile: SessionID) {
        guard let link = links.removeValue(forKey: worker) else { return }
        links[tile] = link
        // Durable intents keep their captured native target. A replacement worker must not
        // inherit permission to replay an old process's instruction.
        let waiting = queuedInputs[worker] ?? []
        queuedInputs[tile, default: []] += waiting.filter { $0.nativeIntentID == nil }
        let retained = waiting.filter { $0.nativeIntentID != nil }
        queuedInputs[worker] = retained.isEmpty ? nil : retained
        save()
        CockpitInstructionReceipts.move(worker, to: tile, defaults: defaults)
    }

    func setCost(_ usage: TokenUsage, model: String?, for worker: SessionID) {
        guard var link = links[worker], link.cost != usage || link.model != model else { return }
        link.cost = usage
        link.model = model
        links[worker] = link
        save()
    }

    func markAccepted(_ worker: SessionID, _ accepted: Bool = true) {
        links[worker]?.accepted = accepted ? true : nil
        save()
    }

    func addApproval(_ pending: PendingDelegation) {
        approvals.append(pending)
        save()
    }

    func takeApproval(_ id: String) -> PendingDelegation? {
        guard let index = approvals.firstIndex(where: { $0.id == id }) else { return nil }
        defer { save() }
        return approvals.remove(at: index)
    }

    func save() {
        syncLocalPlacements(defaults: defaults)
        // Native bodies live only in SQLite. Recovery reconstructs these queue references
        // from waiting journal records; UserDefaults cannot resurrect an interrupted send.
        let legacy = queuedInputs.mapValues { $0.filter { $0.nativeIntentID == nil } }
        let stored = Stored(
            links: Dictionary(uniqueKeysWithValues: links.map { ($0.key.rawValue.uuidString, $0.value) }),
            approvals: approvals,
            inputs: Dictionary(uniqueKeysWithValues: legacy.map { ($0.key.rawValue.uuidString, $0.value.map(\.text)) }),
            queuedInputs: Dictionary(uniqueKeysWithValues: legacy.map { ($0.key.rawValue.uuidString, $0.value) }),
        )
        guard let data = try? CockpitWorkerLinksStorage.encoder.encode(stored), data != lastWritten else { return }
        if let store {
            guard storeWritable else { return }
            guard store.write(data, for: Self.key) else {
                CockpitWorkerLinksStorage.logger.error("worker links not written; the previous document stays")
                return
            }
        } else {
            defaults.set(data, forKey: Self.key)
        }
        lastWritten = data
    }

    /// Drops what a session that left the workspace can no longer use: its link, its waiting inputs
    /// and the approvals it asked for. A live session keeps everything, closed tile included (one link per live tile).
    /// `keepingParents` names leads whose open campaign still needs a finished worker's report as
    /// evidence (`finalMayPrecedeCampaignWorkerReport`); their links stay although the tile is gone.
    /// An unreported worker keeps its link until its ended notice is written, then until that report file
    /// left the inbox (`pending`): the link is the delivery's recipient (`noticeEndedWorker`, TC#137).
    @discardableResult
    func retain(sessions: Set<SessionID>, keepingParents: Set<SessionID> = [], pending: Set<String> = []) -> Int {
        let droppedLinks = links.filter { worker, link in
            !sessions.contains(worker) && link.reported
                && !(keepingParents.contains(link.parent) || pending.contains(link.delegationID))
        }.keys
        let droppedInputs = queuedInputs.keys.filter { !sessions.contains($0) }
        let droppedApprovals = approvals.filter { !sessions.contains($0.requester) }
        let droppedExternal = externalLinks.keys.filter { !sessions.contains($0) }
        if !droppedExternal.isEmpty {
            externalLinks = externalLinks.filter { sessions.contains($0.key) }
            saveExternal()
        }
        guard !droppedLinks.isEmpty || !droppedInputs.isEmpty || !droppedApprovals.isEmpty else { return 0 }
        for worker in droppedLinks {
            links[worker] = nil; launchClasses[worker] = nil
        }
        for session in droppedInputs {
            queuedInputs[session] = nil; lastInputAt[session] = nil; awaitingThread[session] = nil
        }
        approvals.removeAll { !sessions.contains($0.requester) }
        save()
        return droppedLinks.count + droppedInputs.count + droppedApprovals.count
    }

    private static func keyed<Value>(_ values: [String: Value]) -> [SessionID: Value] {
        Dictionary(uniqueKeysWithValues: values.compactMap { key, value in
            UUID(uuidString: key).map { (SessionID(rawValue: $0), value) }
        })
    }
}

/// Inputs waiting for a session to be ready.
extension CockpitWorkerLinks {
    func queue(_ text: String, for session: SessionID, sender: SessionInputSender = .user) {
        queuedInputs[session, default: []].append(.init(text: text, sender: sender, queuedAt: Date()))
        save()
    }

    func removeInput(_ text: String, for session: SessionID) {
        queuedInputs[session]?.removeAll { $0.text == text && $0.nativeIntentID == nil }
        save()
    }

    /// The typed first input of a tile without thread: kept until `threadBound`.
    func holdUntilThread(_ session: SessionID, now: Date = Date()) {
        awaitingThread[session] = now
    }

    func threadBound(_ session: SessionID) {
        guard awaitingThread.removeValue(forKey: session) != nil else { return }
        _ = popInput(for: session)
    }

    /// Typed inputs whose thread did not come within `threadWait`; they leave the queue.
    func releaseUnboundInputs(now: Date = Date()) -> [SessionID] {
        let expired = awaitingThread.filter { now.timeIntervalSince($0.value) >= Self.threadWait }.map(\.key)
        for session in expired {
            threadBound(session)
        }
        return expired
    }

    func acknowledgeInput(_ text: String, for session: SessionID) {
        guard inputs[session]?.first == text else { return }
        _ = popInput(for: session)
    }

    func popInput(for session: SessionID) -> String? {
        guard var queued = queuedInputs[session], !queued.isEmpty else { return nil }
        let first = queued.removeFirst()
        if let intentID = first.nativeIntentID {
            directInputInitialAttempts.remove(intentID)
        }
        queuedInputs[session] = queued.isEmpty ? nil : queued
        lastInputAt[session] = Date()
        save()
        return first.text
    }
}
