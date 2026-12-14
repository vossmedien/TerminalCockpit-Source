import SwiftUI

public struct CockpitStatusBadge: View {
    private let title: String
    private let systemImage: String
    private let color: Color

    public init(title: String, systemImage: String, color: Color) {
        self.title = title
        self.systemImage = systemImage
        self.color = color
    }

    public var body: some View {
        Label(title, systemImage: systemImage)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Status: \(title)")
    }
}
