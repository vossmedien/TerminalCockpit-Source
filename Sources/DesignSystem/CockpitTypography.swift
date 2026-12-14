import CoreGraphics
import Foundation
import SwiftUI

public enum CockpitUIScale: String, CaseIterable, Identifiable, Sendable {
    case system
    case large
    case extraLarge

    public var id: String {
        rawValue
    }

    public var title: String {
        switch self {
        case .system: "System"
        case .large: String(localized: "Groß", bundle: .main)
        case .extraLarge: String(localized: "Sehr groß", bundle: .main)
        }
    }

    public var dynamicTypeSize: DynamicTypeSize? {
        switch self {
        case .system: nil
        case .large: .xLarge
        case .extraLarge: .xxLarge
        }
    }
}

public enum CockpitTypography {
    public static let defaultTerminalFontSize: CGFloat = 13
    public static let minimumTerminalFontSize: CGFloat = 11
    public static let maximumTerminalFontSize: CGFloat = 24

    public static func clampedTerminalFontSize(_ value: Double) -> CGFloat {
        min(max(CGFloat(value), minimumTerminalFontSize), maximumTerminalFontSize)
    }
}

public extension EnvironmentValues {
    @Entry var cockpitTerminalFontSize = CockpitTypography.defaultTerminalFontSize
}
