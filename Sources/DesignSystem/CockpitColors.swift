import AppKit
import SwiftUI

public enum CockpitColors {
    public static let window = Color(nsColor: .windowBackgroundColor)
    public static let navigation = Color(nsColor: .underPageBackgroundColor)
    public static let surface = Color(nsColor: .controlBackgroundColor)
    public static let separator = Color(nsColor: .separatorColor)
    public static let terminal = Color(nsColor: .black)
    public static let terminalText = Color(nsColor: .white)
    public static let terminalMuted = Color(nsColor: .secondaryLabelColor)

    // Status colors for text. The system orange, green and red reach only about 2.3–4:1 on light
    // surfaces; light mode uses darker tones of at least 4.5:1 (WCAG AA), dark mode keeps the system
    // colors (6:1 and more). Fills, bars and borders keep the system colors.
    public static let attentionText = adaptive(light: (0.64, 0.35, 0.0), dark: .systemOrange)
    public static let successText = adaptive(light: (0.12, 0.48, 0.17), dark: .systemGreen)
    public static let criticalText = adaptive(light: (0.70, 0.15, 0.12), dark: .systemRed)

    private static func adaptive(light: (Double, Double, Double), dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? dark : NSColor(srgbRed: light.0, green: light.1, blue: light.2, alpha: 1)
        })
    }
}
