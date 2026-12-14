import CoreDomain
import Foundation
import Observation
import UserNotifications

/// Jev as the Cockpit's first decision instance: settings, the verdicts of the current questions, today's
/// cost and the shadow evaluation. Calls run on the desk actor; this model only caches their results so the
/// synchronous question loop can read them on its next tick.
@MainActor
@Observable
final class CockpitJev {
    static let shared = CockpitJev()
    static let settingsKey = "cockpit.jev.settings"
    /// A live site holds a question this long for its verdict before today's behaviour applies.
    static let verdictWait: TimeInterval = 8
    /// Verdicts kept in memory for the activity view and the shadow evaluation.
    static let recentLimit = 5000

    private(set) var settings: DecisionSettings
    private(set) var isAvailable = false
    private(set) var recent: [DecisionRecord] = []
    private(set) var evaluation = DecisionEvaluation(records: [])
    private(set) var callsToday = 0
    private(set) var costToday = 0.0
    var skippedRounds: [OrchestrationChatMessage] = []
    /// Why Jev is not answering right now; today's behaviour applies meanwhile. Shown, never silent.
    private(set) var failure: String?
    private(set) var evidenceFailure: CockpitJevEvidenceError?
    /// OpenRouter rejects the stored key; only a new key helps (see `CockpitDecisionDesk.keyRejected`).
    private(set) var keyRejected = false
    private(set) var hasKey: Bool?
    /// One notice per missing-key episode; cleared when a key is present again.
    @ObservationIgnored private var missingKeyNoticed = false
    @ObservationIgnored private var keyMissingFromDecision = false
    @ObservationIgnored var notifier: @MainActor (_ id: String, _ title: String, _ body: String) -> Void =
        CockpitJev.postNotice
    var knownProjects = Set<String>()
    @ObservationIgnored private var keyStatus: (@Sendable () -> Bool)?
    @ObservationIgnored private let defaults: UserDefaults?

    /// Settings persist in the given defaults; tests pass nil and keep them in memory.
    init(defaults: UserDefaults? = .cockpit) {
        self.defaults = defaults
        settings = defaults.map(Self.loadSettings) ?? DecisionSettings()
    }

    @ObservationIgnored private(set) var desk: CockpitDecisionDesk?
    @ObservationIgnored var cache: [String: [DecisionSite: DecisionRecord]] = [:]
    @ObservationIgnored var askedAt: [String: Date] = [:]
    @ObservationIgnored var inFlight: [String: UInt64] = [:]
    @ObservationIgnored private var settingsGeneration: UInt64 = 0
    @ObservationIgnored var hasLoadedHistory = false

    func configure(
        service: (any DecisionService)?, log: (any DecisionLogging)?, keyStatus: (@Sendable () -> Bool)? = nil,
    ) {
        guard desk == nil, let service else { return }
        desk = CockpitDecisionDesk(service: service, log: log)
        self.keyStatus = keyStatus
        isAvailable = true
        if keyStatus != nil {
            Task { await refreshKeyStatus() }
        }
    }

    var generation: UInt64 {
        settingsGeneration
    }

    func update(_ change: (inout DecisionSettings) -> Void) {
        var next = settings
        change(&next)
        guard next != settings else { return }
        settings = next
        settingsGeneration &+= 1
        cache.removeAll()
        askedAt.removeAll()
        if let data = try? JSONEncoder().encode(next) {
            defaults?.set(data, forKey: Self.settingsKey)
        }
    }

    /// The cached verdicts for a situation; asks once in the background when there are none yet. The
    /// request is only built when a call is due, so the screen is not read on every tick.
    func verdicts(
        key: String, sites: [DecisionSite], project: String, now: Date = Date(),
        request: () -> DecisionRequest,
    ) -> [DecisionSite: DecisionRecord]? {
        if let cached = cache[key] {
            return cached
        }
        let generation = settingsGeneration
        guard let desk, inFlight[key] != generation, askedAt[key] == nil,
              sites.contains(where: { mode($0, project: project) != .off })
        else { return nil }
        inFlight[key] = generation
        askedAt[key] = now
        let settings = settings
        let request = request()
        Task {
            let records = await desk.consult(request, settings: settings)
            if self.inFlight[key] == generation {
                self.inFlight[key] = nil
            }
            self.remember(Array(records.values))
            if self.settingsGeneration == generation {
                self.cache[key] = records
            }
            await self.refreshDailyUsage()
            await self.noteStatus()
        }
        return nil
    }

    func consult(_ request: DecisionRequest) async -> [DecisionSite: DecisionRecord] {
        guard let desk else { return [:] }
        let generation = settingsGeneration
        let settings = settings
        let records = await desk.consult(request, settings: settings)
        remember(Array(records.values))
        await refreshDailyUsage()
        await noteStatus()
        return settingsGeneration == generation ? records : [:]
    }

    /// Several situations at once, in parallel; used by the prefilter for all sessions of a round.
    func consultAll<ID: Hashable & Sendable>(_ requests: [(ID, DecisionRequest)]) async
        -> [ID: [DecisionSite: DecisionRecord]] {
        guard let desk, !requests.isEmpty else { return [:] }
        let generation = settingsGeneration
        let settings = settings
        var result: [ID: [DecisionSite: DecisionRecord]] = [:]
        await withTaskGroup(of: (ID, [DecisionSite: DecisionRecord]).self) { group in
            for (id, request) in requests {
                group.addTask { await (id, desk.consult(request, settings: settings)) }
            }
            for await (id, records) in group {
                result[id] = records
            }
        }
        remember(result.values.flatMap(\.values))
        await refreshDailyUsage()
        await noteStatus()
        return settingsGeneration == generation ? result : [:]
    }

    @discardableResult
    func settle(
        _ record: DecisionRecord, outcome: String, source: DecisionOutcomeSource? = nil,
    ) -> Task<Void, Never>? {
        guard record.outcome == nil, !recent.contains(where: { $0.id == record.id && $0.outcome != nil })
        else { return nil }
        let at = Date()
        amend(record.id) { $0.outcome = outcome; $0.outcomeAt = at; $0.outcomeSource = source }
        evaluation = DecisionEvaluation(records: recent)
        if let source {
            return persistEvidence { try await $0.settle(record.id, outcome: outcome, source: source, at: at) }
        }
        guard let desk else { reportEvidenceFailure(.deskUnavailable); return nil }
        return Task { await desk.settle(record.id, outcome: outcome, at: at) }
    }

    func applyEffect(_ id: UUID, effect: DecisionEffect) {
        amend(id) {
            if !($0.effects ?? []).contains(where: { $0.id == effect.id }) {
                $0.effects = ($0.effects ?? []) + [effect]
            }
        }
    }

    private func amend(_ id: UUID, _ change: (inout DecisionRecord) -> Void) {
        if let index = recent.firstIndex(where: { $0.id == id }) {
            change(&recent[index])
        }
        for (key, records) in cache {
            for (site, cached) in records where cached.id == id {
                if var updated = cache[key]?[site] {
                    change(&updated); cache[key]?[site] = updated
                }
            }
        }
    }

    func persistEvidence(
        _ write: @escaping @Sendable (CockpitDecisionDesk) async throws -> Void,
    ) -> Task<Void, Never>? {
        CockpitJevEffectEvidence.persist(desk: desk, write: write) { [weak self] error, providerFailure in
            if let error {
                self?.reportEvidenceFailure(error)
            } else {
                self?.evidenceFailure = nil; self?.failure = providerFailure
            }
        }
    }

    func reportEvidenceFailure(_ error: CockpitJevEvidenceError) {
        guard evidenceFailure != error else { return }
        evidenceFailure = error
        failure = error.message
        skippedRounds = Array((skippedRounds + [.init(role: .coordinator, text: error.message, isEvent: true)])
            .suffix(50))
    }

    func loadHistory() async {
        guard !hasLoadedHistory, let desk else { return }
        hasLoadedHistory = true
        let since = Date().addingTimeInterval(-7 * 24 * 3600)
        // Same bound as `remember`, so a busy week cannot grow the in-memory history without limit.
        let history = await desk.records(since: since)
        recent = Array(history.suffix(Self.recentLimit))
        evaluation = DecisionEvaluation(records: recent)
        await refreshDailyUsage()
    }

    private func refreshDailyUsage() async {
        guard let desk else { return }
        let usage = await desk.dailyUsage()
        callsToday = usage.calls
        costToday = usage.spendUSD
    }

    private func remember(_ records: [DecisionRecord]) {
        guard !records.isEmpty else { return }
        recent = Array((recent + records).suffix(Self.recentLimit))
        evaluation = DecisionEvaluation(records: recent)
    }
}

extension CockpitJev {
    /// Reads whether the keychain holds the key, off the main thread.
    func refreshKeyStatus() async {
        guard let keyStatus else { return }
        hasKey = await Task.detached { keyStatus() }.value
        if hasKey == false, settings.enabled {
            noteMissingKey()
        } else if hasKey == true {
            missingKeyNoticed = false
        }
    }

    func noteStatus() async {
        guard let desk else { return }
        let current = await desk.failure ?? evidenceFailure?.message
        await noteKeyRejection(desk.keyRejected, text: current)
        if await desk.keyMissing {
            // A decision found no key: whatever the presence check said, the key is not usable.
            hasKey = false
            keyMissingFromDecision = true
            noteMissingKey()
        } else if keyMissingFromDecision, await desk.failure == nil {
            // A later decision succeeded, so a key is usable after all; a new absence notifies again.
            keyMissingFromDecision = false
            hasKey = true
            missingKeyNoticed = false
        }
        let changed = (current == nil) != (failure == nil)
        failure = current
        guard changed else { return }
        let text = current == nil
            ? String(localized: "**Jev antwortet wieder \(Self.timelineMarker)**", bundle: .main)
            : String(
                localized: "**Jev nicht erreichbar \(Self.timelineMarker)** · heutiges Verhalten gilt",
                bundle: .main,
            )
        skippedRounds = Array((skippedRounds + [.init(role: .coordinator, text: text, isEvent: true)]).suffix(50))
    }

    private func noteKeyRejection(_ rejected: Bool, text: String?) {
        if rejected, !keyRejected {
            noticeRejectedKey(text)
        }
        keyRejected = rejected
    }

    /// One system notification per rejection episode; the Jev view and the canvas card keep showing it.
    private func noticeRejectedKey(_ text: String?) {
        notifier(
            "jev-key-rejected",
            String(localized: "Jev: OpenRouter-Schlüssel abgelehnt", bundle: .main),
            text ?? "",
        )
    }

    /// One notification per missing-key episode (not per decision); the Jev view and canvas card keep showing it.
    private func noteMissingKey() {
        guard !missingKeyNoticed else { return }
        missingKeyNoticed = true
        notifier(
            "jev-key-missing", String(localized: "Jev: OpenRouter-Schlüssel fehlt", bundle: .main),
            CockpitDecisionDesk.missingKeyText,
        )
    }
}
