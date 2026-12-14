import SwiftUI

/// One band pattern for every strip above the grid (artboard `Baender`, "Bänder über dem Raster"):
/// at least 44 pt high, radius 12, `surface`, the role's mark on the left, title and detail in two
/// levels, actions on the right. A "your turn" band takes a 2-pt coral outline; all others a hairline.
public struct CockpitSignalBand<Actions: View>: View {
    public static var minimumHeight: CGFloat {
        44
    }

    private let role: CockpitSignal.Role
    private let title: String
    private let detail: String?
    private let onClose: (() -> Void)?
    private let actions: Actions

    /// `actions` are capsules; the band's one main action is `CockpitSignalBandAction`.
    public init(
        role: CockpitSignal.Role, title: String, detail: String? = nil, onClose: (() -> Void)? = nil,
        @ViewBuilder actions: () -> Actions,
    ) {
        self.role = role
        self.title = title
        self.detail = detail
        self.onClose = onClose
        self.actions = actions()
    }

    public var body: some View {
        HStack(spacing: CockpitSpacing.medium) {
            CockpitSignalRoleMark(role, size: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(CockpitSignal.paper)
                if let detail {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(CockpitSignal.secondary)
                }
            }
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(role.accessibilityLabel(for: title))
            .accessibilityValue(detail ?? "")
            Spacer(minLength: CockpitSpacing.small)
            HStack(spacing: CockpitSpacing.small) {
                actions
                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                    }
                    .buttonStyle(CockpitIconButtonStyle())
                    .accessibilityLabel(String(localized: "Schließen", bundle: .main))
                    .help(String(localized: "Schließen", bundle: .main))
                }
            }
        }
        .padding(.horizontal, CockpitSpacing.medium)
        .padding(.vertical, CockpitSpacing.xSmall)
        .frame(minHeight: Self.minimumHeight)
        .background {
            RoundedRectangle(cornerRadius: CockpitRadius.tile, style: .continuous)
                .fill(CockpitSignal.surface)
                .overlay {
                    RoundedRectangle(cornerRadius: CockpitRadius.tile, style: .continuous)
                        .strokeBorder(
                            role == .yourTurn ? CockpitSignal.action : CockpitSignal.stroke,
                            lineWidth: role == .yourTurn ? 2 : 1,
                        )
                }
        }
    }
}

public extension CockpitSignalBand where Actions == CockpitSignalBandAction {
    /// A band with one action: coral when the band means "your turn", a capsule otherwise.
    init(
        role: CockpitSignal.Role, title: String, detail: String? = nil, actionTitle: String,
        onClose: (() -> Void)? = nil, action: @escaping () -> Void,
    ) {
        self.init(role: role, title: title, detail: detail, onClose: onClose) {
            CockpitSignalBandAction(actionTitle, isMain: role == .yourTurn, action: action)
        }
    }
}

/// A band's action: the coral main action or a capsule.
public struct CockpitSignalBandAction: View {
    private let title: String
    private let isMain: Bool
    private let action: () -> Void

    public init(_ title: String, isMain: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.isMain = isMain
        self.action = action
    }

    public var body: some View {
        if isMain {
            Button(title, action: action).buttonStyle(CockpitSignalActionButtonStyle())
        } else {
            Button(title, action: action).buttonStyle(CockpitSignalCapsuleButtonStyle())
        }
    }
}

/// Stacked bands: at most two stay visible, the rest fold into "+N".
public enum CockpitSignalBandStack {
    public static let maximumVisible = 2

    public static func visibleCount(of total: Int) -> Int {
        min(max(total, 0), maximumVisible)
    }

    public static func overflow(of total: Int) -> Int {
        max(total - maximumVisible, 0)
    }
}
