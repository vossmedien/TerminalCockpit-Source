import Foundation

/// A change to Jev's settings the user asked the orchestrator for in their direct chat
/// (`jev_einstellen`). It touches only the opt-in, the projects, steering and the live sites; the
/// emergency stop, thresholds and limits stay with the settings page.
public struct DecisionSettingsChange: Codable, Equatable, Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case unknownProject(String)
        /// Steering without any project would act nowhere.
        case noProject
        case nothingToChange
    }

    /// Global opt-in ("aktiv").
    public var enabled: Bool?
    /// Live instead of shadow ("eingreifen").
    public var steering: Bool?
    /// Sites that act while steering ("stellen").
    public var sites: [DecisionSite]?
    public var addedProjects: [String]?
    public var removedProjects: [String]?

    enum CodingKeys: String, CodingKey {
        case enabled = "aktiv", steering = "eingreifen", sites = "stellen"
        case addedProjects = "projekte_hinzu", removedProjects = "projekte_weg"
    }

    public init(
        enabled: Bool? = nil, steering: Bool? = nil, sites: [DecisionSite]? = nil,
        addedProjects: [String]? = nil, removedProjects: [String]? = nil,
    ) {
        self.enabled = enabled
        self.steering = steering
        self.sites = sites
        self.addedProjects = addedProjects
        self.removedProjects = removedProjects
    }

    /// The settings with this change. Project titles match case-insensitively among the known
    /// projects and those already chosen; an unknown one fails the whole change. Steering on turns
    /// Jev on and makes the given sites live, else the chosen ones, else all. Steering off keeps
    /// the chosen sites for later, as the settings page's "Beobachten" does.
    public func applied(to settings: DecisionSettings, knownProjects: Set<String>) throws(Failure) -> DecisionSettings {
        guard !isEmpty else { throw .nothingToChange }
        var next = settings
        let candidates = knownProjects.union(settings.projects)
        for title in addedProjects ?? [] {
            try next.projects.insert(Self.resolve(title, among: candidates))
        }
        for title in removedProjects ?? [] {
            try next.projects.remove(Self.resolve(title, among: candidates))
        }
        next.enabled = enabled ?? next.enabled
        next.liveSites = sites.map(Set.init) ?? next.liveSites
        switch steering {
        case true?:
            guard next.allProjects || !next.projects.isEmpty else { throw .noProject }
            next.enabled = true
            next.steeringEnabled = true
            if next.liveSites.isEmpty {
                next.liveSites = Set(DecisionSite.allCases)
            }
        case false?:
            next.steeringEnabled = false
        case nil:
            break
        }
        return next
    }

    public var isEmpty: Bool {
        enabled == nil && steering == nil && sites == nil && (addedProjects ?? []).isEmpty
            && (removedProjects ?? []).isEmpty
    }

    static func resolve(_ title: String, among candidates: Set<String>) throws(Failure) -> String {
        let wanted = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = candidates.first(where: { $0.caseInsensitiveCompare(wanted) == .orderedSame }) else {
            throw .unknownProject(wanted)
        }
        return match
    }
}
