import SwiftUI

public struct CockpitVisualOverrides: Equatable, Sendable {
    public let reduceTransparency: Bool?
    public let increasedContrast: Bool?

    public init(
        reduceTransparency: Bool? = nil,
        increasedContrast: Bool? = nil,
    ) {
        self.reduceTransparency = reduceTransparency
        self.increasedContrast = increasedContrast
    }

    public func resolvedReduceTransparency(systemValue: Bool) -> Bool {
        reduceTransparency ?? systemValue
    }

    public func resolvedIncreasedContrast(systemValue: Bool) -> Bool {
        increasedContrast ?? systemValue
    }
}

public extension EnvironmentValues {
    @Entry var cockpitVisualOverrides: CockpitVisualOverrides = .init()
}
