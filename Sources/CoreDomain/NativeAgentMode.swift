import Foundation

/// Native agent interaction mode a session or worker starts in.
public enum NativeAgentMode: String, Codable, CaseIterable, Sendable {
    case standard
    case plan
    case teamwork
    case goal

    /// Key exposed in external and Leitstand projections; nil for `.standard` to omit default values.
    public var insightKey: String? {
        self == .standard ? nil : rawValue
    }

    public var title: String {
        switch self {
        case .standard: "Standard"
        case .plan: "Plan"
        case .teamwork: "Teamwork"
        case .goal: "Goal"
        }
    }
}
