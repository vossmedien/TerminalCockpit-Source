import SwiftUI

/// Signal's empty state; replaces `ContentUnavailableView` (artboard `Baender`, "Leerzustand"): the
/// symbol in a raised 56-pt circle, a rounded black title, one sentence and at most one capsule.
public struct CockpitSignalEmptyState: View {
    public static let symbolDiameter: CGFloat = 56

    private let title: String
    private let systemImage: String
    private let message: String?
    private let actionTitle: String?
    private let action: (() -> Void)?

    public init(
        _ title: String, systemImage: String, message: String? = nil,
        actionTitle: String? = nil, action: (() -> Void)? = nil,
    ) {
        self.title = title
        self.systemImage = systemImage
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        VStack(spacing: CockpitSpacing.medium) {
            Image(systemName: systemImage)
                .font(.title.weight(.semibold))
                .foregroundStyle(CockpitSignal.secondary)
                .frame(width: Self.symbolDiameter, height: Self.symbolDiameter)
                .background(Circle().fill(CockpitSignal.surfaceRaised))
                .accessibilityHidden(true)
            VStack(spacing: CockpitSpacing.xSmall) {
                Text(title)
                    .font(.cockpitSignal(.title2))
                    .foregroundStyle(CockpitSignal.paper)
                    .accessibilityAddTraits(.isHeader)
                if let message {
                    Text(message)
                        .font(.body)
                        .foregroundStyle(CockpitSignal.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 360)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
        }
        .padding(CockpitSpacing.xLarge)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
