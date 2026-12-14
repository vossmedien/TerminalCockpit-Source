import CoreDomain
import SwiftUI
import UsageFeature

/// Token use per session as horizontal bars: the largest six by name, the rest together.
struct OrchestrationUsageBars: View {
    struct Row: Identifiable {
        let id: String
        let name: String
        let tokens: Int
    }

    let rows: [Row]

    init(sessions: [WorkspaceSession], reports: [SessionID: SessionTokenReport]) {
        rows = Self.rows(sessions.compactMap { session in
            reports[session.id].map { Row(
                id: session.id.rawValue.uuidString,
                name: session.project,
                tokens: $0.usage.total,
            ) }
        })
    }

    static func rows(_ all: [Row], limit: Int = 6) -> [Row] {
        let sorted = all.filter { $0.tokens > 0 }.sorted { $0.tokens > $1.tokens }
        guard sorted.count > limit + 1 else { return sorted }
        let rest = sorted.dropFirst(limit).reduce(0) { $0 + $1.tokens }
        return Array(sorted.prefix(limit))
            + [Row(id: "rest", name: String(localized: "Sonstige", bundle: .main), tokens: rest)]
    }

    var body: some View {
        let maximum = max(rows.map(\.tokens).max() ?? 1, 1)
        let total = max(rows.reduce(0) { $0 + $1.tokens }, 1)
        VStack(spacing: 10) {
            if rows.isEmpty {
                Text(String(localized: "Noch kein Verbrauch gelesen.", bundle: .main))
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(rows) { row in
                HStack(spacing: 12) {
                    Text(row.name).lineLimit(1).frame(width: 180, alignment: .leading)
                    Text(row.tokens.formatted(.number.notation(.compactName))).monospacedDigit()
                        .foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                    ProgressView(value: Double(row.tokens), total: Double(maximum)).tint(.blue)
                    Text((Double(row.tokens) / Double(total)).formatted(.percent.precision(.fractionLength(0))))
                        .monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
            }
        }
    }
}
