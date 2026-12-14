import SwiftUI

/// The rank of an in-window notice (board docs/design/2026-11-16-meldungen-signal): it sets symbol,
/// colour and lifetime, and the stacks order by it. Coral stays reserved for "you are up".
public enum CockpitNoticeRank: Int, Comparable, Sendable, CaseIterable {
    case decision, error, hint, success

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Only a success goes by itself. A hint may report a failure in plain words, so it stays until the
    /// user closes it or its source ends it, like decisions and errors.
    public var lifetime: Duration? {
        self == .success ? .seconds(6) : nil
    }

    public var label: String {
        switch self {
        case .decision: String(localized: "Entscheidung", bundle: .main)
        case .error: String(localized: "Fehler", bundle: .main)
        case .hint: String(localized: "Hinweis", bundle: .main)
        case .success: String(localized: "Erfolg", bundle: .main)
        }
    }

    var symbol: String {
        switch self {
        case .decision: "questionmark"
        case .error: "exclamationmark"
        case .hint: "info"
        case .success: "checkmark"
        }
    }

    /// The symbol's colour; on a filled disc it is the disc.
    public var tint: Color {
        switch self {
        case .decision: CockpitSignal.action
        case .error: CockpitSignal.actionText
        case .hint: CockpitSignal.info
        case .success: CockpitSignal.done
        }
    }

    /// Text in the rank's colour, readable on the card in both appearances.
    var textTint: Color {
        switch self {
        case .decision, .error: CockpitSignal.actionText
        case .hint: CockpitSignal.info
        case .success: CockpitSignal.doneText
        }
    }

    var isFilled: Bool {
        self == .decision || self == .success
    }

    /// VoiceOver hears a new decision or error at once, once per notice `id` in this run: a card that
    /// appears again (a row opened, the stack unfolded, a second window) stays quiet. Hints and
    /// successes wait for the user's turn.
    @MainActor
    public func announce(_ title: String, id: String) {
        guard self == .decision || self == .error, Self.announced.insert(id).inserted else { return }
        if Self.announced.count > 500 {
            Self.announced = [id]
        }
        var announcement = AttributedString("\(label): \(title)")
        announcement.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(announcement).post()
    }

    @MainActor private static var announced: Set<String> = []
}

/// The rank's symbol: a filled disc for decision and success, a ring for error and hint; a spinner
/// while the source still works.
public struct CockpitNoticeSymbol: View {
    private let rank: CockpitNoticeRank
    private let isWorking: Bool

    public init(rank: CockpitNoticeRank, isWorking: Bool = false) {
        self.rank = rank
        self.isWorking = isWorking
    }

    public var body: some View {
        Group {
            if isWorking {
                ProgressView().controlSize(.small)
            } else if rank.isFilled {
                Image(systemName: rank.symbol)
                    .font(.caption.weight(.black))
                    .foregroundStyle(CockpitSignal.onColor)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(rank.tint))
            } else {
                Image(systemName: rank.symbol)
                    .font(.caption.weight(.black))
                    .foregroundStyle(rank.tint)
                    .frame(width: 24, height: 24)
                    .overlay(Circle().strokeBorder(rank.tint, lineWidth: 2))
            }
        }
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
    }
}

/// The card every notice sits on: opaque surface, Signal radius, a 2-pt coral outline for a decision,
/// a hairline otherwise, and a shadow that lifts it off the tiles below. A `nil` width fills the column
/// it sits in (a side panel narrower than the stacks), so text wraps inside the card instead of
/// running over the column's edge.
public struct CockpitNoticeCard: ViewModifier {
    private let rank: CockpitNoticeRank
    private let padding: CGFloat
    private let width: CGFloat?

    public init(
        rank: CockpitNoticeRank, padding: CGFloat = CockpitSpacing.medium,
        width: CGFloat? = CockpitNoticeLayout.width,
    ) {
        self.rank = rank
        self.padding = padding
        self.width = width
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: CockpitSignal.cardRadius, style: .continuous)
        content
            .padding(padding)
            .frame(width: width, alignment: .leading)
            .frame(maxWidth: width ?? .infinity, alignment: .leading)
            .background(shape.fill(CockpitSignal.surface))
            .overlay {
                if rank == .decision {
                    shape.strokeBorder(CockpitSignal.action, lineWidth: 2)
                } else {
                    CockpitSignalOutline(radius: CockpitSignal.cardRadius)
                }
            }
            .clipShape(shape)
            .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
    }
}

public enum CockpitNoticeLayout {
    /// Width of both stacks; the cards never grow over the tiles beside them.
    public static let width: CGFloat = 380
    /// Distance of a stack from the window edge.
    public static let inset: CGFloat = CockpitSpacing.large
    public static let spacing: CGFloat = 6
}

public extension View {
    func cockpitNoticeCard(
        rank: CockpitNoticeRank, padding: CGFloat = CockpitSpacing.medium,
        width: CGFloat? = CockpitNoticeLayout.width,
    ) -> some View {
        modifier(CockpitNoticeCard(rank: rank, padding: padding, width: width))
    }
}

/// An action of a notice: the one primary action is coral and only for decisions, the others are raised
/// capsules.
public struct CockpitNoticeAction: Identifiable {
    public let id: String
    public let title: String
    public let isPrimary: Bool
    public let perform: () -> Void

    public init(_ title: String, id: String? = nil, isPrimary: Bool = false, perform: @escaping () -> Void) {
        self.id = id ?? title
        self.title = title
        self.isPrimary = isPrimary
        self.perform = perform
    }
}

/// A collapsed notice in a stack: rank dot, who or what, the start of the text; a click opens it.
public struct CockpitNoticeRow: View {
    private let rank: CockpitNoticeRank
    private let title: String
    private let detail: String
    private let open: () -> Void

    public init(rank: CockpitNoticeRank, title: String, detail: String, open: @escaping () -> Void) {
        self.rank = rank
        self.title = title
        self.detail = detail
        self.open = open
    }

    public var body: some View {
        Button(action: open) {
            HStack(spacing: CockpitSpacing.small) {
                Circle().fill(rank.tint).frame(width: 8, height: 8)
                Text(verbatim: title).font(.caption.weight(.semibold)).lineLimit(1)
                    .foregroundStyle(CockpitSignal.paper)
                Text(verbatim: detail).font(.caption).lineLimit(1).foregroundStyle(CockpitSignal.secondary)
                Spacer(minLength: CockpitSpacing.xSmall)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold))
                    .foregroundStyle(CockpitSignal.secondary)
            }
            .padding(.horizontal, CockpitSpacing.medium)
            .frame(width: CockpitNoticeLayout.width, alignment: .leading)
            .frame(minHeight: 34)
            .background(
                RoundedRectangle(cornerRadius: CockpitSignal.rowRadius + 2, style: .continuous)
                    .fill(CockpitSignal.surface),
            )
            .overlay(CockpitSignalOutline(radius: CockpitSignal.rowRadius + 2))
            .contentShape(Rectangle())
        }
        .buttonStyle(CockpitSignalPressButtonStyle())
        .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
        .accessibilityLabel(Text(verbatim: "\(rank.label), \(title): \(detail)"))
        .accessibilityHint(String(localized: "Öffnet die Meldung", bundle: .main))
    }
}

/// A count of further notices that a click shows: "+2 weitere Meldungen".
public struct CockpitNoticeOverflowButton: View {
    private let title: String
    private let action: () -> Void

    public init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Text(verbatim: title).font(.caption.weight(.medium))
                .foregroundStyle(CockpitSignal.secondary)
                .padding(.horizontal, CockpitSpacing.medium)
                .frame(minHeight: CockpitLayout.minimumInteractiveSize)
                .background(Capsule().fill(CockpitSignal.surface))
                .overlay(Capsule().strokeBorder(CockpitSignal.stroke))
                .contentShape(Capsule())
        }
        .buttonStyle(CockpitSignalPressButtonStyle())
    }
}
