import DesignSystem
import SwiftUI
import UsageFeature

/// An expanded quota line: name and binding number, the binding window's bar, then which window
/// binds with its reset and, secondary, the other window or the native credits.
struct SidebarUsageLineView: View {
    let line: SidebarUsageLine

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle().fill(line.tint).frame(width: 6, height: 6)
                Text(line.name).font(.caption.weight(.medium)).foregroundStyle(CockpitSignal.paper).lineLimit(1)
                if line.isStale {
                    Image(systemName: "clock.arrow.circlepath").font(.caption2)
                        .foregroundStyle(CockpitSignal.secondary)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 4)
                Text(line.value).font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(line.binding == nil || line.isStale ? CockpitSignal.secondary : line.textTint)
                    .lineLimit(1)
            }
            if let fraction = line.fraction {
                UsageBar(fraction: fraction, tint: line.tint, height: 5, isMuted: line.isStale)
            }
            if line.caption != nil || line.secondaryText != nil {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let caption = line.caption {
                        Text(caption).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    if let secondary = line.secondaryText {
                        Text(secondary).monospacedDigit().lineLimit(1).layoutPriority(1)
                    }
                }
                .font(.caption2)
                .foregroundStyle(CockpitSignal.secondary)
            }
            ForEach(Array(line.modelWindowTexts.enumerated()), id: \.offset) { _, text in
                Text(text).font(.caption2).foregroundStyle(CockpitSignal.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AccessibilityPresentation.usageLine(
            summary: "\(line.name): \(line.value)", note: line.note(at: line.now),
        ))
        .accessibilityAddTraits(.isStaticText)
    }

    private var help: String {
        ["\(line.name): \(line.value)", line.note(at: line.now)].compactMap(\.self).joined(separator: "\n")
    }
}

/// The minimized list: every account with its short name and number in two columns, so the
/// remaining share stays readable without opening the list.
struct SidebarUsageGrid: View {
    let lines: [SidebarUsageLine]
    private let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
            ForEach(lines) { line in
                SidebarUsageGridCell(line: line)
            }
        }
    }
}

private struct SidebarUsageGridCell: View {
    let line: SidebarUsageLine

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Circle().fill(line.isCredit ? CockpitSignal.secondary : line.tint).frame(width: 5, height: 5)
                Text(line.shortName).foregroundStyle(CockpitSignal.paper).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 2)
                Text(line.compactValue).monospacedDigit().fontWeight(.semibold).lineLimit(1)
                    .foregroundStyle(line.isCredit || line.binding == nil || line.isStale
                        ? CockpitSignal.secondary : line.textTint)
            }
            .font(.caption2)
            if let fraction = line.fraction {
                UsageBar(fraction: fraction, tint: line.tint, height: 2, isMuted: line.isStale)
            }
        }
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AccessibilityPresentation.usageLine(
            summary: "\(line.name): \(line.value)", note: line.note(at: line.now),
        ))
        .accessibilityAddTraits(.isStaticText)
    }

    private var help: String {
        ["\(line.name): \(line.value)", line.note(at: line.now)].compactMap(\.self).joined(separator: "\n")
    }
}

struct UsageBar: View {
    let fraction: Double
    let tint: Color
    let height: CGFloat
    var isMuted = false

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(CockpitSignal.trackOff)
                Capsule().fill(tint.gradient).opacity(isMuted ? 0.45 : 1)
                    .frame(width: max(height, proxy.size.width * max(0, min(1, fraction))))
            }
        }
        .frame(height: height)
        .animation(.easeInOut(duration: 0.3), value: fraction)
    }
}
