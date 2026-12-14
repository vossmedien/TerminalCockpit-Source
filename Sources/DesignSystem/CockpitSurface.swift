import SwiftUI

public struct CockpitSurfaceModifier: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    private let selected: Bool

    public init(selected: Bool = false) {
        self.selected = selected
    }

    public func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: CockpitRadius.tile, style: .continuous)
                    .fill(surfaceFill)
            }
            .overlay {
                RoundedRectangle(cornerRadius: CockpitRadius.tile, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: selected ? 2 : 1)
            }
    }

    private var surfaceFill: AnyShapeStyle {
        AnyShapeStyle(CockpitSignal.surface)
    }

    private var borderColor: Color {
        selected ? CockpitSignal.paper : (contrast == .increased ? CockpitSignal.secondary : CockpitSignal.stroke)
    }
}

public extension View {
    func cockpitSurface(selected: Bool = false) -> some View {
        modifier(CockpitSurfaceModifier(selected: selected))
    }
}
