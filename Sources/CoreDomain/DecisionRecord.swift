import Foundation

/// One decision-model verdict next to what the Cockpit did and what actually happened, for the shadow
/// evaluation and the history. Holds no screen text beyond a short redacted excerpt.
public struct DecisionRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    /// The provider attempt that produced this verdict; absent in pre-ledger records.
    public let attemptID: UUID?
    public let at: Date
    public let site: DecisionSite
    public let project: String
    public let sessionID: String?
    public let mode: DecisionMode
    /// The primary verdict: the chosen option, or for approvals "approve"/"hold".
    public let verdict: String
    public let confidence: Double
    public let answers: [String: DecisionAnswer]
    public let costUSD: Double
    public let latency: TimeInterval
    public let model: String
    /// What today's deterministic logic decided in the same situation (word list, grace period).
    public let baseline: String?
    /// A short redacted excerpt of what was judged.
    public let excerpt: String
    /// A later comparison in the verdict's vocabulary; its provenance determines what it can prove.
    public var outcome: String?
    public var outcomeAt: Date?
    /// Absent in legacy comparisons; never infer independent review from their site or mode.
    public var outcomeSource: DecisionOutcomeSource?
    /// Absent means execution is unobserved, including for a live verdict.
    public var effects: [DecisionEffect]?

    public init(
        id: UUID = UUID(), attemptID: UUID? = nil, at: Date = Date(), site: DecisionSite,
        project: String, sessionID: String?,
        mode: DecisionMode, verdict: String, confidence: Double, answers: [String: DecisionAnswer],
        costUSD: Double, latency: TimeInterval, model: String, baseline: String?, excerpt: String,
        outcome: String? = nil, outcomeAt: Date? = nil,
        outcomeSource: DecisionOutcomeSource? = nil, effects: [DecisionEffect]? = nil,
    ) {
        self.id = id
        self.attemptID = attemptID
        self.at = at
        self.site = site
        self.project = project
        self.sessionID = sessionID
        self.mode = mode
        self.verdict = verdict
        self.confidence = confidence
        self.answers = answers
        self.costUSD = costUSD
        self.latency = latency
        self.model = model
        self.baseline = baseline
        self.excerpt = excerpt
        self.outcome = outcome
        self.outcomeAt = outcomeAt
        self.outcomeSource = outcomeSource
        self.effects = effects
    }
}

/// Persists records and later outcomes; implemented by an adapter, never on the main thread.
public protocol DecisionLogging: Sendable {
    func append(_ record: DecisionRecord) async
    func settle(id: UUID, outcome: String, at: Date) async
    func records(since: Date) async -> [DecisionRecord]
    func appendUsageAttempt(_ attempt: DecisionUsageAttempt) async
    func reportUsageCost(id: UUID, costUSD: Double) async
    func usageAttempts(since: Date) async -> [DecisionUsageAttempt]
}

/// One provider attempt, persisted independently of verdict records so daily limits survive failures and restarts.
public struct DecisionUsageAttempt: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let at: Date
    public var reportedCostUSD: Double?

    public init(id: UUID = UUID(), at: Date = Date(), reportedCostUSD: Double? = nil) {
        self.id = id
        self.at = at
        self.reportedCostUSD = reportedCostUSD
    }
}

public extension DecisionLogging {
    func appendUsageAttempt(_: DecisionUsageAttempt) async {}
    func reportUsageCost(id _: UUID, costUSD _: Double) async {}
    func usageAttempts(since _: Date) async -> [DecisionUsageAttempt] {
        []
    }
}

/// Agreement per site and confidence band. Legacy/observational agreement is not measured accuracy.
public struct DecisionEvaluation: Equatable, Sendable {
    public struct Band: Equatable, Sendable {
        public let lowerBound: Double
        public var total = 0
        public var hits = 0

        public var hitRate: Double? {
            total == 0 ? nil : Double(hits) / Double(total)
        }
    }

    public struct Site: Equatable, Sendable {
        public let site: DecisionSite
        public var calls = 0
        public var settled = 0
        public var hits = 0
        public var baselineHits = 0
        public var costUSD = 0.0
        public var bands: [Band] = DecisionEvaluation.bandBounds.map { Band(lowerBound: $0) }
        /// Only independently human-reviewed labels; proxy agreement never enters these bands.
        public var reviewedBands: [Band] = DecisionEvaluation.bandBounds.map { Band(lowerBound: $0) }

        public var hitRate: Double? {
            settled == 0 ? nil : Double(hits) / Double(settled)
        }

        public var baselineHitRate: Double? {
            settled == 0 ? nil : Double(baselineHits) / Double(settled)
        }

        /// Legacy agreement-only calculation. Call reviewedThreshold for a quality-based threshold.
        public func calibratedThreshold(target: Double, minimumSamples: Int = 5) -> Double? {
            var threshold: Double?
            for band in bands.reversed() {
                guard band.total >= minimumSamples, let rate = band.hitRate, rate >= target else { break }
                threshold = band.lowerBound
            }
            return threshold
        }

        /// Exact label agreement on independent reviews, with the same per-band sample requirement.
        public func reviewedThreshold(target: Double, minimumSamples: Int = 5) -> Double? {
            var threshold: Double?
            for band in reviewedBands.reversed() {
                guard band.total >= minimumSamples, let rate = band.hitRate, rate >= target else { break }
                threshold = band.lowerBound
            }
            return threshold
        }
    }

    public static let bandBounds: [Double] = [0, 0.6, 0.8, 0.9, 0.95]
    public var sites: [DecisionSite: Site]

    public init(records: [DecisionRecord]) {
        var sites: [DecisionSite: Site] = [:]
        var reviewedIDs = Set<UUID>()
        for record in records {
            var site = sites[record.site] ?? Site(site: record.site)
            site.calls += 1
            site.costUSD += record.costUSD
            // An external worker's result says nothing about the verdict's session state.
            if let outcome = record.outcome, record.outcomeSource != .externalDelegationReport {
                let hit = Self.agrees(verdict: record.verdict, outcome: outcome, site: record.site)
                site.settled += 1
                site.hits += hit ? 1 : 0
                if let baseline = record.baseline,
                   Self.agrees(verdict: baseline, outcome: outcome, site: record.site) {
                    site.baselineHits += 1
                }
                if let index = Self.bandBounds.lastIndex(where: { record.confidence >= $0 }) {
                    site.bands[index].total += 1
                    site.bands[index].hits += hit ? 1 : 0
                    if record.outcomeSource == .humanReview, reviewedIDs.insert(record.id).inserted {
                        site.reviewedBands[index].total += 1
                        site.reviewedBands[index].hits += record.verdict == outcome ? 1 : 0
                    }
                }
            }
            sites[record.site] = site
        }
        self.sites = sites
    }

    /// For the prefilter only the consequence counts: skip versus a coordinator round.
    public static func agrees(verdict: String, outcome: String, site: DecisionSite) -> Bool {
        guard site == .sessionState else { return verdict == outcome }
        return DecisionSessionStates.skips(verdict) == DecisionSessionStates.skips(outcome)
    }
}

public enum DecisionSessionStates {
    /// States for which the prefilter skips a coordinator round.
    public static let skipped: Set<String> = [
        DecisionCatalog.SessionState.working.rawValue,
        DecisionCatalog.SessionState.needsUser.rawValue,
        DecisionCatalog.SessionState.done.rawValue,
    ]

    public static func skips(_ state: String) -> Bool {
        skipped.contains(state)
    }
}
