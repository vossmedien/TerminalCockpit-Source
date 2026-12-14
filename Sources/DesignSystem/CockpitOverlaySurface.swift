import SwiftUI

public enum CockpitMaterialPolicy {
    public enum SurfaceRole: Equatable, Sendable {
        case window
        case navigation
        case content
        case overlay
        case terminal
        case selection
    }

    public static func requiresOpaqueSurface(
        reduceTransparency: Bool,
        increasedContrast: Bool,
    ) -> Bool {
        reduceTransparency || increasedContrast
    }

    public static func permitsGlass(role: SurfaceRole) -> Bool {
        switch role {
        case .navigation, .overlay, .selection:
            true
        case .window, .content, .terminal:
            false
        }
    }

    public static func accentWashOpacity(
        reduceTransparency: Bool,
        increasedContrast: Bool,
    ) -> Double {
        if increasedContrast {
            return 0.16
        }
        if reduceTransparency {
            return 0.12
        }
        return 0.08
    }
}

public struct CockpitOverlaySurfaceModifier<SurfaceShape: Shape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.cockpitVisualOverrides) private var overrides

    private let shape: SurfaceShape

    public init(shape: SurfaceShape) {
        self.shape = shape
    }

    public func body(content: Content) -> some View {
        content.background {
            shape.fill(fill)
        }
    }

    private var fill: AnyShapeStyle {
        _ = CockpitMaterialPolicy.requiresOpaqueSurface(
            reduceTransparency: overrides.resolvedReduceTransparency(systemValue: reduceTransparency),
            increasedContrast: overrides.resolvedIncreasedContrast(systemValue: contrast == .increased),
        )
        return AnyShapeStyle(CockpitSignal.surface)
    }
}

public extension View {
    func cockpitOverlaySurface(in shape: some Shape) -> some View {
        modifier(CockpitOverlaySurfaceModifier(shape: shape))
    }
}
