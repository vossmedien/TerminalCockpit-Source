import CoreDomain
import DesignSystem
import SwiftUI

struct SubagentRow: View {
    let child: OrchestrationSubagentSnapshot
    var sessionID: SessionID?
    @Environment(\.subagentViewer) private var viewer

    var body: some View {
        if let viewer, let sessionID {
            Button { viewer.open(sessionID: sessionID, child: child) } label: {
                content.contentShape(.rect)
            }
            .buttonStyle(CockpitRowButtonStyle())
            .help(String(localized: "Verlauf dieses Subagenten öffnen", bundle: .main))
        } else {
            content
        }
    }

    private var content: some View {
        HStack(alignment: .top, spacing: 10) {
            SubagentStatusDot(isActive: child.isActive)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(child.displayTitle).font(.callout.weight(.semibold)).lineLimit(1)
                        .foregroundStyle(CockpitSignal.paper)
                    if let role = child.role {
                        CockpitSignalBadge(role)
                    }
                    Spacer(minLength: 4)
                    if let updatedAt = child.updatedAt {
                        Text(updatedAt, format: .relative(presentation: .named))
                            .font(.caption2).foregroundStyle(CockpitSignal.secondary)
                    }
                }
                if let preview = child.preview {
                    Text(preview).font(.caption).lineLimit(2).foregroundStyle(CockpitSignal.secondary)
                        .textSelection(.enabled)
                }
                Text(verbatim: child.modelLine).font(.caption2).foregroundStyle(CockpitSignal.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// A calm status dot: "In Arbeit" while active, a muted dot otherwise. Active subagents get a soft
/// halo instead of a looping pulse, because a repeating animation forces the whole window to redraw
/// every frame.
struct SubagentStatusDot: View {
    let isActive: Bool

    var body: some View {
        Circle()
            .fill(isActive ? CockpitSignal.working : CockpitSignal.secondary.opacity(0.45))
            .frame(width: 8, height: 8)
            .background {
                if isActive {
                    Circle().fill(CockpitSignal.working.opacity(0.25)).frame(width: 14, height: 14)
                }
            }
            .accessibilityHidden(true)
    }
}

extension OrchestrationSubagentSnapshot {
    var isActive: Bool {
        status == "active"
    }

    var displayTitle: String {
        nickname ?? name ?? String(localized: "Subagent \(threadID.suffix(6))", bundle: .main)
    }

    var modelLine: String {
        let model = model ?? String(localized: "Modell unbekannt", bundle: .main)
        let effort = reasoningEffort.map { " · \($0)" } ?? ""
        return "\(statusTitle) · \(model)\(effort)"
    }

    /// Active children first, then the most recently updated ones.
    static func ordered(_ items: [Self]) -> [Self] {
        items.sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive {
                return lhs.isActive
            }
            return (lhs.updatedAt ?? .distantPast) > (rhs.updatedAt ?? .distantPast)
        }
    }
}
