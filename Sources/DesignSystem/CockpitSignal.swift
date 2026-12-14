import AppKit
import SwiftUI

/// The Cockpit iPhone app's "Signal" look on the Mac (docs/DesignReference/ios-redesign-20261031.md,
/// `CompanionApp/Views/Theme.swift`): coral means "your turn", a project's colour names it, everything
/// else stays flat ink. Values and the project hash match the iPhone; every token follows light and dark.
public enum CockpitSignal {
    /// Ground of every screen.
    public static let ink = dynamic(dark: 0x0E0B14, light: 0xF6F3FA)
    /// Cards.
    public static let surface = dynamic(dark: 0x1B1724, light: 0xFFFFFF)
    /// Rows and controls on cards.
    public static let surfaceRaised = dynamic(dark: 0x272133, light: 0xECE7F3)
    /// Empty segments, tracks and placeholders.
    public static let trackOff = dynamic(dark: 0x3A3347, light: 0xD6D0E0)
    /// Text on the ground.
    public static let paper = dynamic(dark: 0xF6F3FA, light: 0x14101C)
    public static let secondary = dynamic(dark: 0xBDB6CC, light: 0x574F64)
    /// Text and symbols on every full colour area, in both appearances.
    public static let onColor = fixed(0x14101C)
    /// Only for "you are up" and the one main action of a view; text on it is `onColor`.
    public static let action = fixed(0xFF6A4D)
    public static let actionText = dynamic(dark: 0xFF8A73, light: 0xB0341A)
    public static let done = fixed(0x4FE3B0)
    public static let doneText = dynamic(dark: 0x4FE3B0, light: 0x0A7557)
    public static let working = fixed(0xFFC24B)
    public static let workingText = dynamic(dark: 0xFFC24B, light: 0x855600)
    public static let info = dynamic(dark: 0x63C8FF, light: 0x0B5F96)
    /// "Bitte prüfen": the iPhone's lilac project slot as a status, with text contrast in light mode.
    public static let review = dynamic(dark: 0xB79CFF, light: 0x5B3FC4)
    public static let stroke = dynamic(dark: 0xF6F3FA, light: 0x14101C, alpha: 0.09)
    /// A disabled main action: the empty-track fill with secondary text (6,1:1 dark, 5,1:1 light), which
    /// also sets it apart from the raised capsules beside it. Fading the coral instead left dark text on
    /// dimmed coral at about 2:1 in both appearances (board issue #24).
    public static let disabledFill = trackOff
    public static let disabledText = secondary
    /// Signal cards are rounder than the system panels (iPhone 26–30 pt, Mac windows are denser).
    public static let cardRadius: CGFloat = 22
    /// Rows in lists and the sidebar.
    public static let rowRadius: CGFloat = 10

    /// Order and hash as on the iPhone, so a project has the same colour on both devices.
    public static let projectHues: [Color] = [
        fixed(0x4FE3B0), fixed(0xB79CFF), fixed(0xC8F24A), fixed(0xFFC24B), fixed(0x63C8FF), fixed(0xFF7EB6),
    ]

    public static func hue(for project: String) -> Color {
        projectHues[hueIndex(for: project)]
    }

    /// FNV-1a over UTF-8, the iPhone's `Theme.hue(for:)`.
    public static func hueIndex(for project: String) -> Int {
        var hash: UInt32 = 2_166_136_261
        for byte in project.utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        return Int(hash % UInt32(projectHues.count))
    }

    private static func fixed(_ value: UInt32) -> Color {
        Color(nsColor: nsColor(value))
    }

    private static func dynamic(dark: UInt32, light: UInt32, alpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            nsColor(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light, alpha: alpha)
        })
    }

    private static func nsColor(_ value: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255, alpha: alpha,
        )
    }
}

public extension Font {
    /// Signal's voice for numbers, titles and names; follows the text size.
    static func cockpitSignal(_ style: Font.TextStyle, _ weight: Font.Weight = .black) -> Font {
        .system(style, design: .rounded, weight: weight)
    }
}

/// A project's colour tile with its initial; fixed size, the name stands next to it.
public struct CockpitMonogram: View {
    private let project: String
    private let size: CGFloat

    public init(project: String, size: CGFloat = 28) {
        self.project = project
        self.size = size
    }

    public var body: some View {
        Text(String(project.prefix(1)).uppercased())
            .font(.system(size: size * 0.5, weight: .black, design: .rounded))
            .foregroundStyle(CockpitSignal.onColor)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.33, style: .continuous).fill(CockpitSignal.hue(for: project)),
            )
            .accessibilityHidden(true)
    }
}

/// Opaque Signal card; a tint draws its outline, never its text.
public struct CockpitSignalCard: ViewModifier {
    private let tint: Color?
    private let padding: CGFloat

    public init(tint: Color? = nil, padding: CGFloat = CockpitSpacing.large) {
        self.tint = tint
        self.padding = padding
    }

    public func body(content: Content) -> some View {
        content
            .padding(padding)
            .background {
                RoundedRectangle(cornerRadius: CockpitSignal.cardRadius, style: .continuous)
                    .fill(CockpitSignal.surface)
                    .overlay {
                        RoundedRectangle(cornerRadius: CockpitSignal.cardRadius, style: .continuous)
                            .strokeBorder(tint ?? CockpitSignal.stroke, lineWidth: tint == nil ? 1 : 2)
                    }
            }
    }
}

/// The one main action of a view: a coral capsule with dark text (6,6:1); disabled it takes
/// `disabledFill` and `disabledText` instead of fading.
public struct CockpitSignalActionButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(isEnabled ? CockpitSignal.onColor : CockpitSignal.disabledText)
            .padding(.horizontal, CockpitSpacing.medium)
            .frame(minHeight: CockpitLayout.minimumInteractiveSize)
            .background(Capsule().fill(
                isEnabled ? CockpitSignal.action.opacity(configuration.isPressed ? 0.8 : 1)
                    : CockpitSignal.disabledFill,
            ))
            .contentShape(Capsule())
    }
}

/// Every other button and filter chip: a raised capsule; `selected` fills it with paper.
public struct CockpitSignalCapsuleButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    private let selected: Bool

    public init(selected: Bool = false) {
        self.selected = selected
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(selected ? .semibold : .regular))
            .foregroundStyle(
                isEnabled ? selected ? CockpitSignal.ink : CockpitSignal.paper : CockpitSignal.disabledText,
            )
            .padding(.horizontal, CockpitSpacing.medium)
            .frame(minHeight: CockpitLayout.minimumInteractiveSize)
            // Disabled fades the fill only: fading the text too left it at 2,8:1 in light mode.
            .background(Capsule().fill(
                isEnabled && selected ? CockpitSignal.paper : CockpitSignal.surfaceRaised.opacity(isEnabled ? 1 : 0.45),
            ))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(Capsule())
    }
}

/// Tactile feedback only, for Signal cards or chips that draw their own surface background.
public struct CockpitSignalPressButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.82 : 1)
    }
}
