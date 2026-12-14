import Foundation

/// The places where the Cockpit asks the decision model before its own rules or the coordinator.
public enum DecisionSite: String, Codable, CaseIterable, Sendable {
    /// What kind of question a session asks (yes/no, choice, open, credentials, money, push/merge): YOLO.
    case questionKind
    /// Where a supervised session stands before a coordinator round: the prefilter.
    case sessionState
    /// Who answers a session's question: the coordinator or the user.
    case responder
    /// Whether a turn that ended hands something to the user, in any language.
    case turnEnd
    /// Whether a terminal approval is reversible and serves the goal.
    case approval
    /// Whether a new session starts with a plan, and who approves it (`DecisionCatalog.planStart`).
    case sessionStart
}

/// Off: today's behaviour. Shadow: the model judges and is logged, the Cockpit does not act on it.
/// Live: the verdict acts, within the fixed guards.
public enum DecisionMode: String, Codable, Sendable {
    case off
    case shadow
    case live
}

/// Opt-in, emergency stop, which sites act and the calibrated thresholds. Everything defaults to off.
public struct DecisionSettings: Codable, Equatable, Sendable {
    /// Global opt-in; state leaves the machine only when this and the project are on.
    public var enabled: Bool
    /// Projects (by title) whose sessions may be sent to the decision model.
    public var projects: Set<String>
    /// Every project, customer projects included, instead of the `projects` list (user decision
    /// 26.10.2026), switched on in the settings; the list stays for switching back.
    public var allProjects: Bool
    /// Stops every call at once and falls back to today's behaviour, regardless of the other settings.
    public var emergencyStop: Bool
    /// The separate switch between shadow evaluation and permitted live effects.
    public var steeringEnabled: Bool
    /// Sites permitted to act while steering is enabled; the others run in shadow.
    public var liveSites: Set<DecisionSite>
    /// Minimum confidence per site for a verdict to act; calibrated from the shadow log.
    public var thresholds: [DecisionSite: Double]
    public var dailyCallLimit: Int
    public var dailySpendLimitUSD: Double

    public init(
        enabled: Bool = false, projects: Set<String> = [], allProjects: Bool = false, emergencyStop: Bool = false,
        liveSites: Set<DecisionSite> = [], thresholds: [DecisionSite: Double] = DecisionSettings.defaultThresholds,
        dailyCallLimit: Int = 4000, dailySpendLimitUSD: Double = 0.5,
        steeringEnabled: Bool? = nil,
    ) {
        self.enabled = enabled
        self.projects = projects
        self.allProjects = allProjects
        self.emergencyStop = emergencyStop
        self.steeringEnabled = steeringEnabled ?? !liveSites.isEmpty
        self.liveSites = liveSites
        self.thresholds = thresholds
        self.dailyCallLimit = dailyCallLimit
        self.dailySpendLimitUSD = dailySpendLimitUSD
    }

    public static let defaultThresholds: [DecisionSite: Double] = [
        .questionKind: 0.9, .sessionState: 0.8, .responder: 0.85, .turnEnd: 0.85, .approval: 0.9,
        .sessionStart: 0.8,
    ]

    /// Hard ceilings in code; settings can lower but never raise them.
    public static let maximumDailyCalls = 20000
    public static let maximumDailySpendUSD = 2.0

    public func threshold(for site: DecisionSite) -> Double {
        thresholds[site] ?? Self.defaultThresholds[site] ?? 0.9
    }

    public func mode(for site: DecisionSite, project: String?) -> DecisionMode {
        guard enabled, !emergencyStop, let project, allProjects || projects.contains(project) else { return .off }
        return steeringEnabled && liveSites.contains(site) ? .live : .shadow
    }

    public var effectiveCallLimit: Int {
        min(max(dailyCallLimit, 0), Self.maximumDailyCalls)
    }

    public var effectiveSpendLimitUSD: Double {
        min(max(dailySpendLimitUSD, 0), Self.maximumDailySpendUSD)
    }
}

public extension DecisionSettings {
    private enum CodingKeys: String, CodingKey {
        case enabled, projects, allProjects, emergencyStop, steeringEnabled, liveSites, thresholds, dailyCallLimit,
             dailySpendLimitUSD
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawThresholds = try container.decodeIfPresent([String: Double].self, forKey: .thresholds) ?? [:]
        var thresholds = Self.defaultThresholds
        for (key, value) in rawThresholds {
            if let site = DecisionSite(rawValue: key) {
                thresholds[site] = value
            }
        }
        let liveSites = try container.decodeIfPresent(Set<DecisionSite>.self, forKey: .liveSites) ?? []
        try self.init(
            enabled: container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false,
            projects: container.decodeIfPresent(Set<String>.self, forKey: .projects) ?? [],
            allProjects: container.decodeIfPresent(Bool.self, forKey: .allProjects) ?? false,
            emergencyStop: container.decodeIfPresent(Bool.self, forKey: .emergencyStop) ?? false,
            liveSites: liveSites,
            thresholds: thresholds,
            dailyCallLimit: container.decodeIfPresent(Int.self, forKey: .dailyCallLimit) ?? 4000,
            dailySpendLimitUSD: container.decodeIfPresent(Double.self, forKey: .dailySpendLimitUSD) ?? 0.5,
            steeringEnabled: container.decodeIfPresent(Bool.self, forKey: .steeringEnabled),
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(projects.sorted(), forKey: .projects)
        try container.encode(allProjects, forKey: .allProjects)
        try container.encode(emergencyStop, forKey: .emergencyStop)
        try container.encode(steeringEnabled, forKey: .steeringEnabled)
        try container.encode(liveSites.map(\.rawValue).sorted(), forKey: .liveSites)
        try container.encode(
            Dictionary(uniqueKeysWithValues: thresholds.map { ($0.key.rawValue, $0.value) }), forKey: .thresholds,
        )
        try container.encode(dailyCallLimit, forKey: .dailyCallLimit)
        try container.encode(dailySpendLimitUSD, forKey: .dailySpendLimitUSD)
    }
}
