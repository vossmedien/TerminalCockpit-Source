import CockpitInboxFeature
import CoreDomain
import Foundation

/// User decision 17.11.2026: one level per project, `normal` unless the user set another. Where automatic
/// work is handed out, the orders of a higher project are planned first and take their account first
/// (`CockpitAccountSelection`). No number of sessions decides, a running session is never displaced, and
/// the app never infers a level of its own.
enum ProjectPriority: String, CaseIterable, Sendable, Comparable {
    case low
    case normal
    case high

    static let standard: ProjectPriority = .normal

    private var rank: Int {
        switch self {
        case .low: 0
        case .normal: 1
        case .high: 2
        }
    }

    static func < (lhs: ProjectPriority, rhs: ProjectPriority) -> Bool {
        lhs.rank < rhs.rank
    }
}

/// The user's level per project, kept by project UUID in the cockpit's defaults. A missing or unknown
/// value is the standard; the project row itself stays untouched, so older workspaces keep working.
enum CockpitProjectPriorityStore {
    static let keyPrefix = "cockpit.project.priority."

    static func key(for projectID: ProjectID) -> String {
        keyPrefix + projectID.rawValue.uuidString.lowercased()
    }

    static func priority(for projectID: ProjectID, defaults: UserDefaults = .cockpit) -> ProjectPriority {
        defaults.string(forKey: key(for: projectID)).flatMap(ProjectPriority.init(rawValue:)) ?? .standard
    }

    /// nil removes the user's value, so the standard applies again.
    static func set(_ priority: ProjectPriority?, for projectID: ProjectID, defaults: UserDefaults = .cockpit) {
        if let priority {
            defaults.set(priority.rawValue, forKey: key(for: projectID))
        } else {
            defaults.removeObject(forKey: key(for: projectID))
        }
    }
}

/// The one ordering of orders that wait for their plan: a higher project's first. Equal levels keep the
/// order they came in, so nothing is reordered by a guess.
enum CockpitProjectPriorityOrder {
    static func ordered<T>(_ items: [T], priority: (T) -> ProjectPriority) -> [T] {
        let rated: [(offset: Int, item: T, level: ProjectPriority)] = items.enumerated().map {
            ($0.offset, $0.element, priority($0.element))
        }
        let ordered = rated.sorted { lhs, rhs in
            lhs.level == rhs.level ? lhs.offset < rhs.offset : lhs.level > rhs.level
        }
        return ordered.map(\.item)
    }
}

extension CockpitRootView {
    /// The level of the project an order works in: the registered project it names, else its
    /// requester's; for an agent outside the Cockpit the project its start resolves
    /// (`externalDelegationProject`). An order whose project is not known is neutral, never rated by a guess.
    func projectPriority(of request: DelegationRequest) -> ProjectPriority {
        let projects = projectController.listedProjects
        let projectID = request.externalAgentID == nil
            ? request.targetProject.flatMap { Self.resolveDelegationProject($0, in: projects)?.id }
            ?? requester(of: request)?.projectID
            : (try? Self.externalDelegationProject(for: request, in: projects))?.id
        return projectID.map { CockpitProjectPriorityStore.priority(for: $0) } ?? .standard
    }

    /// One cycle's orders in the sequence their planning starts.
    func byProjectPriority(_ requests: [DelegationRequest]) -> [DelegationRequest] {
        CockpitProjectPriorityOrder.ordered(requests, priority: projectPriority(of:))
    }
}
