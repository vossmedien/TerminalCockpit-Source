import CoreDomain
import DesignSystem
import SwiftUI

/// Four figures above the board; each one filters the board to its column.
struct OrchestrationKPIRow: View {
    @Binding var filter: OrchestrationOverviewFilter
    let attention: Int
    let running: Int
    let finished: Int
    let tokens: Int

    var body: some View {
        HStack(spacing: CockpitSpacing.medium) {
            tile(.attention, String(localized: "Braucht dich", bundle: .main), "\(attention)", "person", .orange)
            tile(.running, String(localized: "Läuft", bundle: .main), "\(running)", "circle.dashed", .blue)
            tile(.finished, String(localized: "Fertig", bundle: .main), "\(finished)", "checkmark.circle", .green)
            OrchestrationKPITile(
                title: String(localized: "Tokens", bundle: .main),
                value: tokens.formatted(.number.notation(.compactName)), symbol: "chart.bar", tint: .secondary,
                isSelected: false, action: nil,
            )
        }
    }

    private func tile(
        _ target: OrchestrationOverviewFilter, _ title: String, _ value: String, _ symbol: String, _ tint: Color,
    ) -> some View {
        OrchestrationKPITile(
            title: title, value: value, symbol: symbol, tint: tint, isSelected: filter == target,
            action: { filter = filter == target ? .all : target },
        )
    }
}

struct OrchestrationKPITile: View {
    let title: String
    let value: String
    let symbol: String
    let tint: Color
    let isSelected: Bool
    let action: (() -> Void)?

    var body: some View {
        Button { action?() } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.title3).foregroundStyle(tint)
                    .frame(width: 40, height: 40)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.callout).foregroundStyle(.secondary)
                    Text(value).font(.title2.bold()).monospacedDigit()
                }
                Spacer(minLength: 0)
            }
            .padding(14).frame(maxWidth: .infinity)
            .background(.quaternary.opacity(isSelected ? 0.7 : 0.35), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(isSelected ? tint : .clear, lineWidth: 1.5))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain).disabled(action == nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A column of the board: a tinted symbol, the title, the count and its cards.
struct OrchestrationBoardColumn<Content: View>: View {
    let title: String
    let symbol: String
    let tint: Color
    let count: Int
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.title3).foregroundStyle(tint)
                Text(title).font(.title3.bold())
                Spacer()
                if count >= 1 {
                    Text(verbatim: "\(count)").font(.callout.bold().monospacedDigit())
                        .padding(.horizontal, 8).padding(.vertical, 2).background(.quaternary, in: Capsule())
                }
            }
            .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            content
            Spacer(minLength: 0)
        }
        .padding(14).frame(maxWidth: .infinity, minHeight: 220, alignment: .topLeading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 18))
    }
}

/// The board's empty column text, calm and short.
struct OrchestrationBoardEmpty: View {
    let text: String
    let symbol: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.title).foregroundStyle(.tertiary)
            Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 28)
    }
}
