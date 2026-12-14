import CoreDomain
import SwiftUI

struct OrchestrationSubagentsView: View {
    let snapshot: OrchestrationTaskSnapshot

    var body: some View {
        if let subagents = snapshot.subagents {
            DisclosureGroup {
                if subagents.items.isEmpty {
                    Text(String(localized: "Keine direkten Subagenten gefunden", bundle: .main))
                        .foregroundStyle(.secondary)
                }
                ForEach(subagents.items, id: \.threadID) { child in
                    SubagentRow(child: child)
                }
                if subagents.hasMore {
                    Text(String(localized: "Weitere direkte Subagenten vorhanden", bundle: .main))
                        .foregroundStyle(.secondary)
                }
            } label: {
                Text(String(localized: "Direkte Subagenten: \(subagents.items.count)", bundle: .main))
            }
            .font(.callout)
        } else {
            Text(String(localized: "Subagentenstatus unbekannt", bundle: .main))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
