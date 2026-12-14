import Foundation

public extension ProjectDataClass {
    /// Class order from open to locked. `unknown` never ranks below a recorded class.
    var rank: Int {
        switch self {
        case .publicProject: 0
        case .customer: 1
        case .privateData: 2
        case .secret: 3
        case .unknown: 4
        }
    }

    /// Classes that need the user's explicit release before an external provider starts.
    var needsRelease: Bool {
        self != .publicProject
    }
}

public extension DelegationTaskClass {
    var rank: Int {
        switch self {
        case .mechanical: 0
        case .routine: 1
        case .demanding: 2
        }
    }
}

public extension ModelDataPolicy {
    /// Worse policies win: `zeroRetention` < `logging` < `training` < `unknown`.
    var severity: Int {
        switch self {
        case .zeroRetention: 0
        case .logging: 1
        case .training: 2
        case .unknown: 3
        }
    }

    func stricter(than other: ModelDataPolicy) -> ModelDataPolicy {
        severity >= other.severity ? self : other
    }
}
