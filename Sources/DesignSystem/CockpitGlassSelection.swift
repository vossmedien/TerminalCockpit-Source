import SwiftUI

public struct CockpitGlassSelectionModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.cockpitVisualOverrides) private var overrides

    private let selected: Bool

    public init(selected: Bool) {
        self.selected = selected
    }

    public func body(content: Content) -> some View {
        if !selected {
            content
        } else {
            let increasedContrast = CockpitMaterialPolicy.requiresOpaqueSurface(
                reduceTransparency: overrides.resolvedReduceTransparency(systemValue: reduceTransparency),
                increasedContrast: overrides.resolvedIncreasedContrast(systemValue: contrast == .increased),
            )
            content
                .background(
                    CockpitSignal.surfaceRaised,
                    in: .rect(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
                )
                .overlay {
                    RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous)
                        .strokeBorder(increasedContrast ? CockpitSignal.paper : CockpitSignal.stroke)
                }
        }
    }
}

public extension View {
    func cockpitGlassSelection(_ selected: Bool) -> some View {
        modifier(CockpitGlassSelectionModifier(selected: selected))
    }
}
