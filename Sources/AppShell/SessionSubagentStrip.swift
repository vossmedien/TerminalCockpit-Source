import CoreDomain
import DesignSystem
import SwiftUI

/// Running subagents of a session as clickable chips directly under its header, and its running
/// shells and monitors as dashed chips; each opens in the viewer. A workflow run is named only
/// while none of its agents is known to run; it has no transcript of its own, like in the list.
struct SessionSubagentStrip: View {
    let sessionID: SessionID
    @Environment(\.sessionBackgroundWork) private var backgroundWork
    @Environment(\.sessionSubagents) private var subagents
    @Environment(\.subagentViewer) private var viewer

    var body: some View {
        let running = backgroundWork[sessionID]?.running ?? []
        if !running.isEmpty {
            let agents = running.filter { $0.kind == .subagent }
            let busyRuns = Set(agents.compactMap(\.parentID))
            let runs = running.filter { $0.kind == .workflow && !busyRuns.contains($0.id) }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: CockpitSpacing.xSmall) {
                    Image(systemName: agents.isEmpty && runs.isEmpty ? "hourglass" : "arrow.triangle.branch")
                        .foregroundStyle(tint)
                    ForEach(agents) { item in
                        chip(item.snapshot(in: subagents, sessionID: sessionID))
                    }
                    ForEach(runs) { runChip($0) }
                    ForEach(running.filter { !$0.isAgent }) { item in
                        taskChip(item)
                    }
                }
                .padding(.horizontal, CockpitSpacing.small)
                .padding(.vertical, 4)
            }
            .background(tint.opacity(0.06))
        }
    }

    /// Work behind an idle main agent; green stays for the main agent's own turn.
    private var tint: Color {
        SessionStatus.background(1).color
    }

    private func runChip(_ item: SessionBackgroundWork.Item) -> some View {
        HStack(spacing: 5) {
            SubagentStatusDot(isActive: true)
            Label(item.label, systemImage: item.kind.symbol).fontWeight(.medium).lineLimit(1)
        }
        .font(.caption)
        .foregroundStyle(CockpitSignal.paper)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(CockpitSignal.surfaceRaised, in: Capsule())
        .help(String(localized: "Workflow läuft; seine Subagenten erscheinen, sobald sie starten", bundle: .main))
    }

    private func chip(_ child: OrchestrationSubagentSnapshot) -> some View {
        Button { viewer?.open(sessionID: sessionID, child: child) } label: {
            HStack(spacing: 5) {
                SubagentStatusDot(isActive: true)
                Text(child.displayTitle).fontWeight(.medium).foregroundStyle(CockpitSignal.paper).lineLimit(1)
                if let role = child.role {
                    Text(role).foregroundStyle(CockpitSignal.secondary).lineLimit(1)
                }
            }
            .font(.caption)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(CockpitSignal.surfaceRaised, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(CockpitRowButtonStyle())
        .help(child.preview ?? String(localized: "Verlauf dieses Subagenten öffnen", bundle: .main))
    }

    private func taskChip(_ item: SessionBackgroundWork.Item) -> some View {
        Button { viewer?.open(sessionID: sessionID, item: item) } label: {
            HStack(spacing: 5) {
                Image(systemName: item.kind.symbol).foregroundStyle(CockpitSignal.info)
                Text(item.label).fontWeight(.medium).foregroundStyle(CockpitSignal.paper).lineLimit(1)
                    .frame(maxWidth: 220, alignment: .leading)
            }
            .font(.caption)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .overlay(Capsule().strokeBorder(
                CockpitSignal.info.opacity(0.7),
                style: StrokeStyle(lineWidth: 1, dash: [3, 2]),
            ))
            .contentShape(Capsule())
        }
        .buttonStyle(CockpitRowButtonStyle())
        .help(item.lastEvent ?? String(localized: "Ausgabe öffnen", bundle: .main))
    }
}
