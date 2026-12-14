import SwiftUI

/// A sheet or small window: ink ground under the whole content, forms and lists included. Native
/// controls keep the system accent; the main action takes `CockpitSignalActionButtonStyle`.
public struct CockpitSignalSheet: ViewModifier {
    public init() {}

    public func body(content: Content) -> some View {
        content
            .foregroundStyle(CockpitSignal.paper)
            .scrollContentBackground(.hidden)
            .cockpitSignalWindowScrollers()
            .background(CockpitSignal.ink)
            .presentationBackground(CockpitSignal.ink)
    }
}

/// A popover on the card colour, so it reads as a raised Signal card over the ink. Its text takes paper
/// explicitly: the system popover is vibrant, and vibrant primary text on an opaque card fades to grey.
public struct CockpitSignalPopover: ViewModifier {
    public init() {}

    public func body(content: Content) -> some View {
        content
            .foregroundStyle(CockpitSignal.paper)
            .scrollContentBackground(.hidden)
            .cockpitSignalWindowScrollers()
            .background(CockpitSignal.surface)
            .presentationBackground(CockpitSignal.surface)
    }
}

/// The selected row of a list such as the sidebar: a raised rounded row instead of the system glass.
/// Increased contrast adds a paper outline, because raised on surface alone is a small step.
public struct CockpitSignalSelection: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.cockpitVisualOverrides) private var overrides
    private let selected: Bool

    public init(selected: Bool) {
        self.selected = selected
    }

    public func body(content: Content) -> some View {
        content.background {
            if selected {
                RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous)
                    .fill(CockpitSignal.surfaceRaised)
                    .overlay {
                        RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous)
                            .strokeBorder(
                                overrides.resolvedIncreasedContrast(systemValue: contrast == .increased)
                                    ? CockpitSignal.paper : CockpitSignal.stroke,
                            )
                    }
            }
        }
    }
}

/// The hairline around a Signal card; increased contrast (system or override) draws it in the secondary
/// text colour, because the 9 % stroke alone barely separates white cards from the light ground.
public struct CockpitSignalOutline: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.cockpitVisualOverrides) private var overrides
    private let radius: CGFloat

    public init(radius: CGFloat) {
        self.radius = radius
    }

    public var body: some View {
        let increased = overrides.resolvedIncreasedContrast(systemValue: contrast == .increased)
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .strokeBorder(increased ? CockpitSignal.secondary : CockpitSignal.stroke)
    }
}

/// A count beside a title: raised capsule, or coral with dark text when it means "your turn".
public struct CockpitSignalCount: View {
    private let count: Int
    private let isYourTurn: Bool

    public init(_ count: Int, isYourTurn: Bool = false) {
        self.count = count
        self.isYourTurn = isYourTurn
    }

    public var body: some View {
        Text(count, format: .number)
            .font(.caption.monospacedDigit().weight(.bold))
            .foregroundStyle(isYourTurn ? CockpitSignal.onColor : CockpitSignal.paper)
            .padding(.horizontal, 7).padding(.vertical, 1)
            .background(Capsule().fill(isYourTurn ? CockpitSignal.action : CockpitSignal.surfaceRaised))
    }
}

public extension View {
    func cockpitSignalCard(tint: Color? = nil, padding: CGFloat = CockpitSpacing.large) -> some View {
        modifier(CockpitSignalCard(tint: tint, padding: padding))
    }

    /// A Signal card without its own padding, for rows and panels that pad themselves.
    func cockpitSignalSurface(radius: CGFloat = CockpitRadius.tile) -> some View {
        background {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(CockpitSignal.surface)
                .overlay { CockpitSignalOutline(radius: radius) }
        }
    }

    /// A multi-line text field inside a Signal sheet: the sheet hides scroll backgrounds, so the editor
    /// draws its own raised field and outline to stay recognisable as an input.
    func cockpitSignalTextField() -> some View {
        scrollContentBackground(.hidden)
            .padding(CockpitSpacing.xSmall)
            .background(CockpitSignal.surfaceRaised, in: .rect(cornerRadius: CockpitSignal.rowRadius))
            .overlay { CockpitSignalOutline(radius: CockpitSignal.rowRadius) }
    }

    func cockpitSignalSheet() -> some View {
        modifier(CockpitSignalSheet())
    }

    func cockpitSignalPopover() -> some View {
        modifier(CockpitSignalPopover())
    }

    func cockpitSignalSelection(_ selected: Bool) -> some View {
        modifier(CockpitSignalSelection(selected: selected))
    }

    /// `sheet(isPresented:)` on the Signal ground; every Cockpit sheet goes through it.
    func cockpitSheet(
        isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> some View,
    ) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) { content().cockpitSignalSheet() }
    }

    /// `sheet(item:)` on the Signal ground.
    func cockpitSheet<Item: Identifiable>(
        item: Binding<Item?>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping (Item) -> some View,
    ) -> some View {
        sheet(item: item, onDismiss: onDismiss) { content($0).cockpitSignalSheet() }
    }

    /// Flexible bounds for resizable Signal sheets and popovers (`ideal` opens comfortably, edges
    /// grow freely and shrink down to `min` without clipping).
    func cockpitResizableSheet(
        minWidth: CGFloat, idealWidth: CGFloat, minHeight: CGFloat, idealHeight: CGFloat,
    ) -> some View {
        frame(
            minWidth: minWidth, idealWidth: idealWidth, maxWidth: .infinity,
            minHeight: minHeight, idealHeight: idealHeight, maxHeight: .infinity,
        )
        .presentationSizing(.fitted)
    }
}
