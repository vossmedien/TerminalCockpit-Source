import CoreDomain
import DesignSystem
import SwiftUI

struct JevAgentActivity: View {
    let sessions: [WorkspaceSession]
    let summaries: [SessionID: SessionSubagentSummary]
    let openSession: (SessionID) -> Void

    private var parents: [WorkspaceSession] {
        sessions.filter { summaries[$0.id]?.items.isEmpty == false }.sorted {
            let left = summaries[$0.id]?.activeCount ?? 0
            let right = summaries[$1.id]?.activeCount ?? 0
            return left == right ? $0.project < $1.project : left > right
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Was die Subagenten tun").font(.cockpitSignal(.title2)).foregroundStyle(CockpitSignal.paper)
            Text(
                "Nach Session gruppiert. Ein Klick öffnet den Subagentenverlauf.",
            )
            .font(.callout).foregroundStyle(CockpitSignal.secondary)
            if parents.isEmpty {
                Label(
                    summaries.isEmpty ? "Noch kein bestätigter Subagentenstand" : "Keine Subagenten im erfassten Stand",
                    systemImage: "arrow.triangle.branch",
                )
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                .foregroundStyle(CockpitSignal.secondary)
                .background(CockpitSignal.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            ForEach(parents, id: \.id) { session in
                if let summary = summaries[session.id] {
                    group(session, summary: summary)
                }
            }
            let unknown = sessions.count { summaries[$0.id] == nil }
            if unknown > 0 {
                Text(
                    "\(unknown) Sessions ohne bestätigten Stand; dort könnten weitere Subagenten laufen.",
                )
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
        }
    }

    private func group(_ session: WorkspaceSession, summary: SessionSubagentSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.project).font(.headline).foregroundStyle(CockpitSignal.paper)
                    Text(session.session).font(.caption).foregroundStyle(CockpitSignal.secondary)
                }
                Spacer()
                Text("\(summary.activeCount) aktiv · \(summary.countTitle) erfasst").font(.caption)
                Button("Session öffnen") { openSession(session.id) }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
            let captured = summary.capturedAt.formatted(date: .abbreviated, time: .shortened)
            Text("Stand \(captured)\(summary.isFresh ? "" : " · möglicherweise veraltet")")
                .font(.caption2).foregroundStyle(summary.isFresh ? CockpitSignal.secondary : CockpitSignal.workingText)
            Divider()
            ForEach(OrchestrationSubagentSnapshot.ordered(summary.items), id: \.threadID) {
                SubagentRow(child: $0, sessionID: session.id)
            }
            if summary.hasMore {
                Text("Weitere ältere Subagenten vorhanden.").font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
        }
        .padding(16)
        .background(CockpitSignal.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(CockpitSignalOutline(radius: 16))
    }
}
