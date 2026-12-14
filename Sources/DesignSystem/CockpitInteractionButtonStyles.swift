import SwiftUI

public enum CockpitControlInteraction {
    public static func fillOpacity(
        isHovered: Bool,
        isPressed: Bool,
        isActive: Bool,
        increasedContrast: Bool,
    ) -> Double {
        let base: Double = if isPressed {
            0.32
        } else if isHovered {
            0.24
        } else if isActive {
            0.12
        } else {
            0
        }
        return min(base + (increasedContrast && base > 0 ? 0.08 : 0), 0.40)
    }

    public static func borderOpacity(
        isHovered: Bool,
        isPressed: Bool,
        isActive: Bool,
        increasedContrast: Bool,
    ) -> Double {
        let base: Double = if isPressed {
            0.64
        } else if isHovered {
            0.52
        } else if isActive {
            0.28
        } else {
            0
        }
        return min(base + (increasedContrast && base > 0 ? 0.14 : 0), 0.78)
    }

    public static func scale(isPressed: Bool, reduceMotion: Bool) -> CGFloat {
        isPressed && !reduceMotion ? 0.97 : 1
    }
}

public struct CockpitIconButtonStyle: ButtonStyle {
    private let isActive: Bool

    public init(isActive: Bool = false) {
        self.isActive = isActive
    }

    public func makeBody(configuration: Configuration) -> some View {
        CockpitControlButtonBody(
            configuration: configuration,
            isActive: isActive,
            horizontalPadding: 0,
        )
    }
}

public struct CockpitInlineButtonStyle: ButtonStyle {
    private let isActive: Bool

    public init(isActive: Bool = false) {
        self.isActive = isActive
    }

    public func makeBody(configuration: Configuration) -> some View {
        CockpitControlButtonBody(
            configuration: configuration,
            isActive: isActive,
            horizontalPadding: CockpitSpacing.xSmall,
        )
    }
}

public struct CockpitRowButtonStyle: ButtonStyle {
    private let showsHover: Bool

    public init(showsHover: Bool = true) {
        self.showsHover = showsHover
    }

    public func makeBody(configuration: Configuration) -> some View {
        CockpitRowButtonBody(configuration: configuration, showsHover: showsHover)
    }
}

private struct CockpitControlButtonBody: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    let configuration: ButtonStyle.Configuration
    let isActive: Bool
    let horizontalPadding: CGFloat

    var body: some View {
        configuration.label
            .padding(.horizontal, horizontalPadding)
            .frame(
                minWidth: CockpitLayout.minimumInteractiveSize,
                minHeight: CockpitLayout.minimumInteractiveSize,
            )
            .contentShape(.rect)
            .background(fill, in: shape)
            .overlay { shape.strokeBorder(border, lineWidth: borderWidth) }
            .scaleEffect(
                CockpitControlInteraction.scale(
                    isPressed: isVisuallyPressed,
                    reduceMotion: reduceMotion,
                ),
            )
            .opacity(isEnabled ? 1 : 0.45)
            .animation(CockpitMotion.standard(reduceMotion: reduceMotion), value: isHovered)
            .animation(CockpitMotion.standard(reduceMotion: reduceMotion), value: configuration.isPressed)
            .onHover { isHovered = $0 }
    }

    /// Controls sit inside round Liquid Glass toolbar groups and capsules; a capsule keeps the
    /// hover and active state concentric (a circle for square icon buttons, a pill otherwise).
    private var shape: Capsule {
        Capsule(style: .continuous)
    }

    private var fill: Color {
        (isActive ? CockpitSignal.info : CockpitSignal.paper).opacity(
            CockpitControlInteraction.fillOpacity(
                isHovered: isVisuallyHovered,
                isPressed: isVisuallyPressed,
                isActive: isActive,
                increasedContrast: contrast == .increased,
            ),
        )
    }

    private var border: Color {
        (isActive ? CockpitSignal.info : CockpitSignal.paper).opacity(
            CockpitControlInteraction.borderOpacity(
                isHovered: isVisuallyHovered,
                isPressed: isVisuallyPressed,
                isActive: isActive,
                increasedContrast: contrast == .increased,
            ),
        )
    }

    private var borderWidth: CGFloat {
        contrast == .increased && (isVisuallyHovered || isVisuallyPressed || isActive) ? 1.5 : 1
    }

    private var isVisuallyHovered: Bool {
        isEnabled && isHovered
    }

    private var isVisuallyPressed: Bool {
        isEnabled && configuration.isPressed
    }
}

private struct CockpitRowButtonBody: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    let configuration: ButtonStyle.Configuration
    let showsHover: Bool

    var body: some View {
        configuration.label
            .contentShape(.rect)
            // Signal rule (board 2026-11-20-signal-alle-bereiche, `Regeln`): hover is the raised row, pressed
            // the track tone, radius 10; the grey primary wash read as the old look (TC#24 D2).
            .background(rowFill, in: .rect(cornerRadius: CockpitSignal.rowRadius, style: .continuous))
            .scaleEffect(
                CockpitControlInteraction.scale(
                    isPressed: isEnabled && configuration.isPressed,
                    reduceMotion: reduceMotion,
                ),
            )
            .opacity(isEnabled ? 1 : 0.45)
            .animation(CockpitMotion.standard(reduceMotion: reduceMotion), value: isHovered)
            .animation(CockpitMotion.standard(reduceMotion: reduceMotion), value: configuration.isPressed)
            .onHover { isHovered = $0 }
    }

    private var rowFill: Color {
        if isEnabled, configuration.isPressed {
            return CockpitSignal.trackOff
        }
        guard showsHover, isEnabled, isHovered else { return .clear }
        return contrast == .increased ? CockpitSignal.trackOff : CockpitSignal.surfaceRaised
    }
}
