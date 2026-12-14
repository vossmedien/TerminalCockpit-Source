import SwiftUI

/// The one badge size on tiles and rows (artboard `Baender`, "Kachel-Badges"): a 22-pt capsule with
/// caption text in its role on `surfaceRaised`; only "your turn" is filled coral with dark text.
public struct CockpitSignalBadge: View {
    public static let height: CGFloat = 22

    private let title: String
    private let systemImage: String?
    private let role: CockpitSignal.Role

    public init(_ title: String, systemImage: String? = nil, role: CockpitSignal.Role = .neutral) {
        self.title = title
        self.systemImage = systemImage
        self.role = role
    }

    public var body: some View {
        HStack(spacing: CockpitSpacing.xSmall) {
            if let systemImage {
                Image(systemName: systemImage).imageScale(.small)
            }
            Text(title).lineLimit(1)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(role == .yourTurn ? CockpitSignal.onColor : role.text)
        .padding(.horizontal, CockpitSpacing.small)
        .frame(height: Self.height)
        .background(Capsule().fill(role == .yourTurn ? CockpitSignal.action : CockpitSignal.surfaceRaised))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(role.accessibilityLabel(for: title))
    }
}
