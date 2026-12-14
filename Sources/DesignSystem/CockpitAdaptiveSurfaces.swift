import SwiftUI

public struct CockpitNavigationSurfaceModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.cockpitVisualOverrides) private var overrides

    public func body(content: Content) -> some View {
        content.background(fill)
    }

    private var fill: AnyShapeStyle {
        _ = CockpitMaterialPolicy.requiresOpaqueSurface(
            reduceTransparency: overrides.resolvedReduceTransparency(systemValue: reduceTransparency),
            increasedContrast: overrides.resolvedIncreasedContrast(systemValue: contrast == .increased),
        )
        return AnyShapeStyle(CockpitSignal.surface)
    }
}

public struct CockpitAccentWashModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.cockpitVisualOverrides) private var overrides

    public func body(content: Content) -> some View {
        content.background(Color.accentColor.opacity(opacity))
    }

    private var opacity: Double {
        CockpitMaterialPolicy.accentWashOpacity(
            reduceTransparency: overrides.resolvedReduceTransparency(systemValue: reduceTransparency),
            increasedContrast: overrides.resolvedIncreasedContrast(systemValue: contrast == .increased),
        )
    }
}

public extension View {
    func cockpitNavigationSurface() -> some View {
        modifier(CockpitNavigationSurfaceModifier())
    }

    func cockpitAccentWash() -> some View {
        modifier(CockpitAccentWashModifier())
    }
}
