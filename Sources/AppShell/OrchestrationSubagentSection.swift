import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// Native subagents of one project session inside its orchestration card: active ones stay
/// visible, finished ones collapse behind a disclosure.
struct OrchestrationSubagentSection: View {
    let subagents: OrchestrationSubagentCollection
    let isFresh: Bool
    var sessionID: SessionID?
    @State private var showsFinished = false

    private var knownCount: String {
        subagents.hasMore ? "\(subagents.items.count)+" : "\(subagents.items.count)"
    }

    var body: some View {
        let ordered = OrchestrationSubagentSnapshot.ordered(subagents.items)
        let active = ordered.filter(\.isActive)
        let finished = ordered.filter { !$0.isActive }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch").foregroundStyle(.tint)
                Text(String(localized: "Subagenten", bundle: .main)).font(.caption.weight(.semibold))
                Text(String(localized: "\(active.count) aktiv · \(knownCount) bekannt", bundle: .main))
                    .font(.caption).foregroundStyle(.secondary)
                if !isFresh {
                    Image(systemName: "clock.arrow.circlepath").font(.caption2).foregroundStyle(.secondary)
                        .help(String(localized: "Stand möglicherweise veraltet", bundle: .main))
                }
            }
            ForEach(active, id: \.threadID) { SubagentRow(child: $0, sessionID: sessionID) }
            if !finished.isEmpty {
                DisclosureGroup(isExpanded: $showsFinished) {
                    ForEach(finished.prefix(8), id: \.threadID) { SubagentRow(child: $0, sessionID: sessionID) }
                } label: {
                    Text(String(localized: "Zuletzt beendet (\(finished.count))", bundle: .main))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
