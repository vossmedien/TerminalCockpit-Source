import SwiftUI

/// Hover belongs to the complete visible row, while buttons and menus retain separate actions.
private struct CockpitRowHoverSurface: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background(
                hoverFill,
                in: .rect(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
            )
            .contentShape(.rect)
            .onHover { isHovered = $0 }
            .animation(CockpitMotion.standard(reduceMotion: reduceMotion), value: isHovered)
    }

    private var hoverFill: Color {
        guard isHovered else { return .clear }
        return contrast == .increased ? CockpitSignal.trackOff : CockpitSignal.surfaceRaised
    }
}

public extension View {
    func cockpitRowHoverSurface() -> some View {
        modifier(CockpitRowHoverSurface())
    }
}
