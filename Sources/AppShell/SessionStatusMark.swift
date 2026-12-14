import DesignSystem
import ReleaseChannelFeature
import SwiftUI

/// The status ring: an arc while working, three quarters with subagents, dashed with background
/// work, dotted and grey while that work is not known yet, a check when done. It stands still: a
/// turning ring makes SwiftUI lay out the whole window every frame, and with a dozen sessions that
/// costs the terminals their smoothness. Only a finish moves, once (`sessionFinishGlow`).
struct SessionStatusMark: View {
    let status: SessionStatus
    var size: CGFloat = 12

    var body: some View {
        ZStack {
            switch status {
            case .working:
                Circle().stroke(status.color.opacity(0.25), lineWidth: line)
                Circle().trim(from: 0, to: 0.35).stroke(status.color, style: .init(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            case .subagents:
                Circle().stroke(status.color.opacity(0.25), lineWidth: line)
                Circle().trim(from: 0, to: 0.75).stroke(status.color, style: .init(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            case .background:
                Circle().stroke(status.color, style: .init(lineWidth: line, dash: [size / 5, size / 7]))
            case .ready:
                Circle().stroke(status.color.opacity(0.6), lineWidth: line)
            default:
                Image(systemName: status.symbol).resizable().scaledToFit().foregroundStyle(status.color)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var line: CGFloat {
        max(1.5, size / 7)
    }
}

/// Ring and word together, with one VoiceOver label; the building block every view uses.
struct SessionStatusLabel: View {
    let status: SessionStatus
    var font: Font = .callout
    var markSize: CGFloat = 12
    var showsWord = true
    /// A marked reply of the session ("⚠︎ Abweichung", `CockpitReplyFlags`) beside the status, which
    /// it does not change.
    var flag: String?
    /// A finished result the user has not looked at yet (`CockpitSessionResults`).
    var unread: String?

    var body: some View {
        HStack(spacing: 6) {
            SessionStatusMark(status: status, size: markSize)
                .sessionFinishGlow(status)
            if showsWord {
                Text(status.title).font(font)
                    .foregroundStyle(status == .ready ? CockpitSignal.secondary : status.color)
                    .lineLimit(1)
            }
            if let flag {
                // A marked reply is a hint beside the status, not "your turn" (board `Regeln`, roles).
                Text(showsWord ? flag : String(flag.prefix(1))).font(font)
                    .foregroundStyle(CockpitSignal.Role.info.text).lineLimit(1)
            }
            if unread != nil {
                SessionUnreadResultDot(size: max(6, markSize / 2))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            [String(localized: "Status: \(status.title)", bundle: .main), flag, unread]
                .compactMap(\.self)
                .joined(separator: ", "),
        )
    }
}

/// A small, quiet dot for an unread finished result, in the "Hinweis" role: the status keeps its
/// own shape and word.
struct SessionUnreadResultDot: View {
    var size: CGFloat = 6

    var body: some View {
        Circle()
            .fill(CockpitSignal.Role.info.text)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
