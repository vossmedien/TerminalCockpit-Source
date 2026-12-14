import CoreDomain
import DesignSystem
import SwiftUI

/// A session's background work: shells and monitors, subagents with each workflow run's agents
/// grouped under it, and what ended lately. Every row but a workflow run opens in the viewer.
struct SessionBackgroundList: View {
    let sessionID: SessionID
    /// The work as the header knows it; the list adds each item's newest event.
    let known: SessionBackgroundWork
    @Environment(\.sessionSubagents) private var subagents

    init(sessionID: SessionID, work: SessionBackgroundWork) {
        self.sessionID = sessionID
        known = work
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Im Hintergrund", bundle: .main))
                .font(.cockpitSignal(.headline)).foregroundStyle(CockpitSignal.paper)
            HStack(spacing: 0) {
                Text(work.capturedAt, format: .relative(presentation: .named))
                if work.isStale {
                    Text(String(localized: " · Stand möglicherweise veraltet", bundle: .main))
                        .foregroundStyle(CockpitSignal.Role.info.text)
                }
            }
            .font(.caption).foregroundStyle(CockpitSignal.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    let tasks = work.running.filter { !$0.isAgent }
                    if !tasks.isEmpty {
                        heading(String(localized: "Shells & Monitore", bundle: .main))
                        ForEach(tasks) { BackgroundTaskRow(item: $0, sessionID: sessionID) }
                    }
                    let agents = work.items.filter { $0.isAgent && !$0.hasEnded && $0.parentID == nil }
                    if !agents.isEmpty {
                        heading(String(localized: "Subagenten", bundle: .main))
                        ForEach(agents) { row($0) }
                    }
                    finished
                    if work.hasMore {
                        Text(String(localized: "Weitere ältere Subagenten vorhanden", bundle: .main))
                            .font(.caption).foregroundStyle(CockpitSignal.secondary)
                    }
                }
            }
            .frame(maxHeight: 420)
        }
        .padding(CockpitSpacing.large)
        .frame(width: 400)
    }

    /// With each item's newest event, as of the last look.
    private var work: SessionBackgroundWork {
        ClaudeActivityMonitor.shared.details[sessionID].map { $0.merging(known) } ?? known
    }

    @ViewBuilder
    private var finished: some View {
        let ended = work.items.filter { $0.hasEnded && $0.parentID == nil }
        if !ended.isEmpty {
            DisclosureGroup {
                ForEach(ended) { row($0) }
            } label: {
                Text(String(localized: "Zuletzt beendet (\(ended.count))", bundle: .main))
                    .font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.secondary)
            }
        }
    }

    @ViewBuilder
    private func row(_ item: SessionBackgroundWork.Item) -> some View {
        if item.kind == .workflow {
            let agents = work.items.filter { $0.parentID == item.id }
            DisclosureGroup {
                ForEach(agents) { SubagentRow(
                    child: $0.snapshot(in: subagents, sessionID: sessionID),
                    sessionID: sessionID,
                ) }
            } label: {
                SubagentRow(child: item.snapshot(in: subagents, sessionID: sessionID))
            }
        } else if item.isAgent {
            SubagentRow(child: item.snapshot(in: subagents, sessionID: sessionID), sessionID: sessionID)
        } else {
            BackgroundTaskRow(item: item, sessionID: sessionID)
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.secondary)
    }
}

/// A background shell or monitor: what it runs, since when, and the last thing it reported.
struct BackgroundTaskRow: View {
    let item: SessionBackgroundWork.Item
    let sessionID: SessionID
    @Environment(\.subagentViewer) private var viewer

    var body: some View {
        Button { viewer?.open(sessionID: sessionID, item: item) } label: {
            HStack(alignment: .top, spacing: 10) {
                SubagentStatusDot(isActive: item.isRunning).padding(.top, 5)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Label(item.label, systemImage: item.kind.symbol)
                            .font(.callout.weight(.semibold)).lineLimit(1)
                            .foregroundStyle(CockpitSignal.paper)
                        Spacer(minLength: 4)
                        if let started = item.startedAt {
                            Text(started, format: .relative(presentation: .named))
                                .font(.caption2).foregroundStyle(CockpitSignal.secondary)
                        }
                    }
                    if let event = item.lastEvent {
                        Text(event).font(.caption).lineLimit(2).foregroundStyle(CockpitSignal.secondary)
                    }
                    Text(verbatim: "\(item.kind.title) · \(item.state.title)").font(.caption2)
                        .foregroundStyle(CockpitSignal.secondary)
                }
            }
            .padding(.vertical, 2)
            .contentShape(.rect)
        }
        .buttonStyle(CockpitRowButtonStyle())
        .disabled(viewer == nil)
        .help(String(localized: "Ausgabe öffnen", bundle: .main))
        .accessibilityElement(children: .combine)
    }
}
