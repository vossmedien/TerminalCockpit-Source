import CloudKit
import CompanionAPI
import Foundation
import Observation

/// Mirrors Mac-owned zones, retaining a cache for immediate display.
@MainActor
@Observable
final class CompanionSync {
    private(set) var heartbeat: CompanionHeartbeat?
    private(set) var sessions: [UUID: CompanionSessionSnapshot] = [:]
    private(set) var orchestrator: CompanionOrchestratorSnapshot?
    private(set) var questions: [String: CompanionQuestion] = [:]
    private(set) var inbox: [String: CompanionInboxEvent] = [:]
    private(set) var chat: [UUID: CompanionChatMessage] = [:]
    private(set) var results: [UUID: CompanionCommandResult] = [:]
    private(set) var voiceReplies: [UUID: CompanionVoiceReply] = [:]
    /// The Mac's receipts of this phone's commands (`CompanionReceipts`, TC#59), by command ID.
    private(set) var receipts: [UUID: CompanionDeliveryReceipt] = [:]
    private(set) var lastError: String?
    private(set) var isAccountAvailable = true
    private(set) var lastRefresh: Date?

    let transport: CompanionTransport
    let presence: CompanionPresenceLease // The phone's presence lease on this connection (TC#59).
    @ObservationIgnored private var notificationRecordNames: Set<String> = []
    @ObservationIgnored private(set) var notificationsCurrent = false
    @ObservationIgnored private(set) var notificationQuestions: [String: CompanionQuestion] = [:]
    @ObservationIgnored private var isRefreshing = false
    @ObservationIgnored private var refreshesAgain = false
    @ObservationIgnored private var refreshRevision = UUID()
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var subscriptionsPrepared = false
    @ObservationIgnored private var prepareAfter = Date.distantPast
    @ObservationIgnored private var retryDelay: TimeInterval = 2
    @ObservationIgnored private var refreshWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored var envelopes: [String: CompanionEnvelope] = [:]
    @ObservationIgnored private var refreshError: (any Error)?
    @ObservationIgnored private var connectionErrors = CompanionConnectionErrors()
    @ObservationIgnored private let cache: CompanionMirrorCache?
    @ObservationIgnored private var cacheLoad: Task<Void, Never>?
    /// Bumped by `reset`, so a cache read or a token from before it cannot bring the old mirror back.
    @ObservationIgnored private var cacheGeneration = 0
    /// The receipts zone is read with the first refresh, after its silent push and while a command waits.
    @ObservationIgnored var receiptsDue = true
    @ObservationIgnored var wantsReceipts: (@MainActor () -> Bool)?
    /// Receipts as they arrive, with the phone time they became visible (the measurement log).
    @ObservationIgnored var onReceipts: (@MainActor ([CompanionDeliveryReceipt], Date) -> Void)?
    @ObservationIgnored var onApplied: (@MainActor () async -> Void)?
    @ObservationIgnored var receivedFiles: [UUID: CompanionFileReply] = [:]

    init(
        transport: CompanionTransport, defaults: UserDefaults = CompanionAppGroup.defaults, cachesToDisk: Bool = true,
        cacheDirectory: URL = CompanionAppGroup.containerURL,
    ) {
        self.transport = transport
        self.defaults = defaults
        presence = CompanionPresenceLease(transport: transport)
        cache = cachesToDisk ? CompanionMirrorCache(directory: cacheDirectory) : nil
        if let cache {
            // Read and decoded off the main thread; the first refresh waits for it (cold start, TC#59).
            cacheLoad = Task { [weak self, startedAt = Date()] in
                await self?.adoptCache(cache.load(), generation: 0, startedAt: startedAt)
            }
        }
    }

    /// An activation replaces suspended work; push setup cannot hold the fresh data read hostage.
    func start() async {
        subscriptionsPrepared = false
        await refresh(restarting: true)
    }

    /// Push completion and presentation wait for the latest complete notification reconciliation.
    func refresh(restarting: Bool = false, lane: Set<CompanionZone> = []) async {
        if restarting {
            refreshRevision = UUID()
            isRefreshing = false
            refreshesAgain = false
            preparation?.cancel()
            preparation = nil
        }
        let revision = refreshRevision
        prepareIfNeeded()
        guard !isRefreshing else {
            refreshesAgain = true
            await waitForRefresh()
            return
        }
        isRefreshing = true
        var lane = lane
        if lane.isEmpty {
            await CompanionNotificationReconciliation.removeUnboundNotifications()
        }
        repeat {
            guard revision == refreshRevision else { await waitForRefresh(); return }
            refreshesAgain = false
            await refreshOnce(revision: revision, lane: lane)
            lane = []
            guard revision == refreshRevision else { await waitForRefresh(); return }
        } while refreshesAgain
        isRefreshing = false
        let waiters = refreshWaiters
        refreshWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func refreshOnce(revision: UUID, lane: Set<CompanionZone>) async {
        guard lane.isEmpty else { return await readLane(lane, revision: revision) }
        notificationsCurrent = false
        await cacheLoad?.value
        guard revision == refreshRevision else { return }
        do {
            // Recover older cursors once; persist cache before advancing any token.
            let cacheVersion = "companion.cacheBeforeToken.v1"
            if cache != nil, !defaults.bool(forKey: cacheVersion) {
                defaults.removeObject(forKey: "companion.token.\(CompanionZone.state.rawValue)")
            }
            for zone in [CompanionZone.state, .alerts] {
                guard try await read(zone, revision: revision) else { return }
                if cache != nil, zone == .state {
                    defaults.set(true, forKey: cacheVersion)
                }
            }
            await readReceiptsIfDue(revision: revision)
            guard revision == refreshRevision else { return }
            refreshError = nil
            lastError = connectionErrors.afterRefresh()
            lastRefresh = Date()
            await finishSync(revision: revision)
        } catch {
            guard revision == refreshRevision else { return }
            refreshError = error
            lastError = connectionErrors.afterRefresh(error)
        }
    }

    func apply(_ changes: CompanionChanges) {
        guard !changes.items.isEmpty || !changes.deletedRecordNames.isEmpty else { return }
        notificationRecordNames.formUnion(changes.items.filter { $0.kind.zone == .alerts }.map(\.recordName))
        notificationRecordNames.formUnion(changes.deletedRecordNames.filter {
            $0.hasPrefix("question.") || $0.hasPrefix("milestone.")
        })
        for envelope in changes.items.map(consumingFileReply) {
            envelopes[envelope.recordName] = retainingSessionHistory(envelope, previous: envelopes[envelope.recordName])
        }
        changes.deletedRecordNames.forEach { envelopes[$0] = nil }
        adopt(CompanionMirror(envelopes))
        let arrived = changes.items.filter { $0.kind == .deliveryReceipt }
            .compactMap { try? $0.decode(CompanionDeliveryReceipt.self) }
        guard !arrived.isEmpty else { return }
        onReceipts?(arrived, Date())
    }

    private func finishSync(revision: UUID) async {
        let open = Set(questions.keys)
        CompanionSnoozes.forget(except: open.union(quietOpenQuestionIDs))
        let names = notificationRecordNames.union(envelopes.values.filter { $0.kind.zone == .alerts }.map(\.recordName))
        let current = await CompanionNotificationReconciliation.readCurrentAlerts(
            transport, knownRecordNames: names, finalize: { effect in
                guard revision == self.refreshRevision else { return false }
                return try effect()
            },
        )
        guard revision == refreshRevision else { return }
        notificationsCurrent = current != nil
        notificationQuestions = Dictionary(
            (current?.questions ?? []).map { ($0.questionID, $0) }, uniquingKeysWith: { _, latest in latest },
        )
        if let current {
            notificationRecordNames.removeAll()
            let shown = current.questions.filter {
                !CompanionSnoozes.isSnoozed($0.questionID) && !CompanionSnoozes.isDone($0)
                    && $0.isDelivering != true && $0.isAttentionSuppressed != true
            }
            await Self.removeStaleNotifications(
                open: Set(shown.map(\.questionID)), milestones: Set(current.milestones.map(\.milestoneID)),
                replacingGenericWith: shown, isCurrent: { revision == self.refreshRevision },
            )
            guard revision == refreshRevision else { return }
            await CompanionNotificationBadge.reconcile(allowedOccurrences: Set(
                shown.map(CompanionNotificationPrivacy.occurrenceID)
                    + current.milestones.map(CompanionNotificationPrivacy.occurrenceID),
            ), isCurrent: { revision == self.refreshRevision })
        }
        guard revision == refreshRevision else { return }
        await onApplied?()
    }

    /// Forget everything mirrored, e.g. after the Mac disconnected the companion.
    func reset() {
        envelopes = [:]
        receivedFiles.removeAll()
        cacheGeneration += 1
        for zone in CompanionZone.allCases {
            defaults.removeObject(forKey: "companion.token.\(zone.rawValue)")
        }
        adopt(CompanionMirror(envelopes))
        guard let cache else { return }
        Task {
            do { try await cache.reset() } catch { lastError = error.localizedDescription }
        }
    }
}

extension CompanionSync {
    /// Returns once the cached mirror is applied (or there was none).
    func waitForCache() async {
        await cacheLoad?.value
    }

    /// Applies one zone's changes, writes them to the cache and only then advances the zone's token.
    func read(_ zone: CompanionZone, revision: UUID) async throws -> Bool {
        let key = "companion.token.\(zone.rawValue)"
        let generation = cacheGeneration
        let changes = try await transport.changes(in: zone, since: defaults.data(forKey: key))
        guard generation == cacheGeneration, revision == refreshRevision else { return false }
        apply(changes)
        try await persist(changes)
        // A reset meanwhile dropped the mirror and its tokens: this token must not come back.
        guard generation == cacheGeneration, revision == refreshRevision else { return false }
        defaults.set(changes.token, forKey: key)
        return true
    }

    /// An older Mac has no receipts zone and CloudKit may refuse for load: the state zone's results still
    /// settle every command, so a failed read here costs no refresh.
    private func readReceiptsIfDue(revision: UUID) async {
        guard receiptsDue || wantsReceipts?() == true else { return }
        if await (try? read(.receipts, revision: revision)) == true {
            receiptsDue = false
        }
    }

    private func adopt(_ mirror: CompanionMirror) {
        heartbeat = mirror.heartbeat
        orchestrator = mirror.orchestrator
        sessions = mirror.sessions
        questions = mirror.questions
        inbox = mirror.inbox
        chat = mirror.chat
        results = mirror.results
        voiceReplies = mirror.voiceReplies
        receipts = mirror.receipts
    }

    /// The cache read at launch, decoded off the main thread; here only assigned. A refresh waits for
    /// it, so nothing newer can be in the mirror yet, unless `reset` came first.
    private func adoptCache(_ loaded: CompanionMirrorCache.Loaded, generation: Int, startedAt: Date) {
        guard generation == cacheGeneration, envelopes.isEmpty else { return }
        envelopes = loaded.envelopes
        adopt(loaded.mirror)
        PushLog.recordColdStart(
            cacheSeconds: Date().timeIntervalSince(startedAt), records: loaded.envelopes.count,
            sinceLaunch: PushLog.secondsSinceProcessStart(), in: defaults,
        )
    }

    /// Only what changed goes to disk: the changed records as stored here, and the removals.
    private func persist(_ changes: CompanionChanges) async throws {
        guard let cache, !changes.items.isEmpty || !changes.deletedRecordNames.isEmpty else { return }
        let names = Set(changes.items.map(\.recordName))
        let upserts = names.compactMap { envelopes[$0] }
        let removed = names.filter { envelopes[$0] == nil }.sorted() + changes.deletedRecordNames
        try await cache.record(upserts: upserts, deleted: removed)
    }

    private func waitForRefresh() async {
        guard isRefreshing else { return }
        await withCheckedContinuation { refreshWaiters.append($0) }
    }

    private func prepareIfNeeded() {
        guard !subscriptionsPrepared, preparation == nil, Date() >= prepareAfter else { return }
        let revision = refreshRevision
        preparation = Task {
            let available = await transport.isAccountAvailable()
            guard revision == refreshRevision, !Task.isCancelled else { return }
            isAccountAvailable = available
            do {
                // The receipts zone wakes the phone silently: a few writes per command (TC#59).
                try await transport.prepare(subscriptions: [.alert(.alerts), .silent(.receipts)])
                guard revision == refreshRevision, !Task.isCancelled else { return }
                subscriptionsPrepared = true
                retryDelay = 2
                prepareAfter = .distantPast
                connectionErrors.recordPrepareSuccess()
            } catch {
                guard revision == refreshRevision, !Task.isCancelled else { return }
                connectionErrors.recordPrepareFailure(error)
                prepareAfter = Date().addingTimeInterval(max(retryDelay, (error as? CKError)?.retryAfterSeconds ?? 0))
                retryDelay = min(retryDelay * 2, 60)
            }
            lastError = connectionErrors.afterRefresh(refreshError)
            preparation = nil
        }
    }
}
