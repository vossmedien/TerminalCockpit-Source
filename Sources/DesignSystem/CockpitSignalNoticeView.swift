import SwiftUI

/// One notice of the window's stacks, the same anatomy for every source: rank symbol, rank and context,
/// title, the full message, at most two actions and the close button. A notice with a lifetime shows it
/// as a timeline at its foot and starts it again after the pointer leaves it. The stack that owns the
/// notices announces new decisions and errors (`CockpitNoticeRank.announce`).
public struct CockpitSignalNotice<Details: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var remaining: CGFloat = 1

    private let rank: CockpitNoticeRank
    private let context: String?
    private let title: String
    private let message: String?
    private let count: Int
    private let isWorking: Bool
    private let lifetime: Duration?
    private let actions: [CockpitNoticeAction]
    private let dismiss: (() -> Void)?
    private let details: Details

    public init(
        rank: CockpitNoticeRank, context: String? = nil, title: String, message: String? = nil, count: Int = 1,
        isWorking: Bool = false, expires: Bool = true, actions: [CockpitNoticeAction] = [],
        dismiss: (() -> Void)?, @ViewBuilder details: () -> Details = { EmptyView() },
    ) {
        self.rank = rank
        self.context = context
        self.title = title
        self.message = message
        self.count = count
        self.isWorking = isWorking
        // A running source ends its notice itself; `expires: false` keeps even a success until closed.
        lifetime = isWorking || !expires ? nil : rank.lifetime
        self.actions = actions
        self.dismiss = dismiss
        self.details = details()
    }

    public var body: some View {
        HStack(alignment: .top, spacing: CockpitSpacing.small + 2) {
            CockpitNoticeSymbol(rank: rank, isWorking: isWorking)
            VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
                eyebrow
                Text(verbatim: title).font(.cockpitSignal(.callout, .heavy))
                    .foregroundStyle(CockpitSignal.paper)
                    .fixedSize(horizontal: false, vertical: true)
                if let message, !message.isEmpty {
                    Text(verbatim: message).font(.callout).foregroundStyle(CockpitSignal.secondary)
                        .lineLimit(6)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if !actions.isEmpty || Details.self != EmptyView.self {
                    HStack(spacing: CockpitSpacing.small) {
                        ForEach(actions) { action($0) }
                        details
                    }
                    .padding(.top, CockpitSpacing.xSmall)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            closeButton
        }
        .cockpitNoticeCard(rank: rank)
        .overlay(alignment: .bottomLeading) {
            timeline.clipShape(RoundedRectangle(cornerRadius: CockpitSignal.cardRadius, style: .continuous))
        }
        // The title and eyebrow already say it; a label of the card would repeat it (TC#362 A8).
        .accessibilityElement(children: .contain)
        .onHover { isHovered = $0 }
        // The lifetime is part of the key: a start that worked and then succeeded keeps its card, and
        // its success must still run down without the pointer passing over it.
        .task(id: LifetimeRun(isHovered: isHovered, lifetime: lifetime)) { await runLifetime() }
    }

    private var eyebrow: some View {
        let parts = [rank.label, context].compactMap(\.self).filter { !$0.isEmpty }
        return HStack(spacing: CockpitSpacing.xSmall) {
            Text(verbatim: parts.joined(separator: " · ")).font(.caption.weight(.semibold))
                .foregroundStyle(rank.textTint).lineLimit(1)
            if count > 1 {
                Text(verbatim: "×\(count)").font(.caption.weight(.bold)).monospacedDigit()
                    .foregroundStyle(CockpitSignal.secondary)
            }
        }
    }

    private func action(_ action: CockpitNoticeAction) -> some View {
        Group {
            if action.isPrimary {
                Button(action.title, action: action.perform).buttonStyle(CockpitSignalActionButtonStyle())
            } else {
                Button(action.title, action: action.perform).buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
        }
        .font(.caption)
    }

    @ViewBuilder
    private var closeButton: some View {
        if let dismiss {
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.caption.weight(.bold))
            }
            .buttonStyle(CockpitIconButtonStyle())
            .foregroundStyle(CockpitSignal.secondary)
            .help(String(localized: "Meldung schließen", bundle: .main))
            .accessibilityLabel(String(localized: "Meldung schließen", bundle: .main))
        }
    }

    @ViewBuilder
    private var timeline: some View {
        if lifetime != nil, !reduceMotion {
            GeometryReader { proxy in
                Rectangle().fill(rank.textTint)
                    .frame(width: proxy.size.width * remaining, height: 3)
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// Runs down while the pointer is elsewhere; hovering stops it and fills the timeline again.
    private func runLifetime() async {
        guard let lifetime, let dismiss else { return }
        var reset = Transaction()
        reset.disablesAnimations = true
        withTransaction(reset) { remaining = 1 }
        guard !isHovered else { return }
        let seconds = Double(lifetime.components.seconds)
        if !reduceMotion {
            withAnimation(.linear(duration: seconds)) { remaining = 0 }
        }
        guard await (try? Task.sleep(for: lifetime)) != nil else { return }
        dismiss()
    }
}

private struct LifetimeRun: Hashable {
    let isHovered: Bool
    let lifetime: Duration?
}
