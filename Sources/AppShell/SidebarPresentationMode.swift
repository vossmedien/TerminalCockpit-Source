import DesignSystem
import Foundation

public enum SidebarPresentationMode: String, CaseIterable, Sendable {
    case expanded
    case compact
    case hidden

    public var next: Self {
        switch self {
        case .expanded: .compact
        case .compact: .hidden
        case .hidden: .expanded
        }
    }

    public func effectiveMode(windowWidth: CGFloat, compactsForFocus: Bool) -> Self {
        guard self == .expanded else { return self }
        if compactsForFocus || windowWidth < 940 {
            return .compact
        }
        return .expanded
    }

    public var localizedTitle: String {
        switch self {
        case .expanded: String(localized: "Breit", bundle: .main)
        case .compact: String(localized: "Kompakt", bundle: .main)
        case .hidden: String(localized: "Ausgeblendet", bundle: .main)
        }
    }
}
