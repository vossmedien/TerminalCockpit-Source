import CockpitInboxFeature
import DesignSystem
import ReleaseChannelFeature
import SwiftUI

/// One scope's activity: workers, processes and subagents that still run, and what ended lately,
/// collapsed. Every row jumps to its tile, output or transcript.
struct WorkerActivityList: View {
    let scope: WorkerActivity.Scope
    let title: String
    var dismiss: () -> Void = {}
    @Environment(\.workerActivity) private var activity
    @AppStorage(LeitstandSetting.relayKey) private var relay = ""
    @State private var showsEnded = false

    var body: some View {
        let entries = activity.entries(for: scope)
        let live = entries.filter { !$0.status.hasEnded }
        let ended = entries.filter(\.status.hasEnded)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.cockpitSignal(.headline)).foregroundStyle(CockpitSignal.paper)
                Spacer(minLength: 8)
                stopControl
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(WorkerActivity.Kind.allCases, id: \.self) { kind in
                        section(kind, live.filter { $0.kind == kind })
                    }
                    if !ended.isEmpty {
                        DisclosureGroup(isExpanded: $showsEnded) {
                            ForEach(ended) { row($0) }
                        } label: {
                            Text(String(localized: "Kürzlich beendet (\(ended.count))", bundle: .main))
                                .font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.secondary)
                        }
                    }
                }
            }
            .frame(maxHeight: 440)
            Divider()
            // The overview of every worker and process is the web dashboard's.
            Button(String(localized: "Alle Worker & Prozesse im Dashboard anzeigen", bundle: .main)) {
                dismiss()
                activity.openOverview()
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .disabled(LeitstandSetting.relayURL(relay) == nil)
            .help(LeitstandSetting.relayURL(relay) == nil ? LeitstandSetting.missingDashboardHint : "")
        }
        .padding()
        .frame(width: 440)
        .background(CockpitSignal.surface)
    }

    /// A session's or project's list stops or resumes that scope; requester and global lists do not.
    @ViewBuilder
    private var stopControl: some View {
        let latch = CockpitScopeStopLatch.shared
        switch scope {
        case let .project(id):
            if latch.isStopped(project: id) {
                ScopeStopLockBadge(scope: .project(id))
            } else {
                ScopeStopButton(scope: .project(id), title: activity.projectName(for: id) ?? title)
                    .simultaneousGesture(TapGesture().onEnded { dismiss() })
            }
        case let .session(id):
            if latch.isStopped(session: id) {
                ScopeStopLockBadge(scope: .session(id, includesWorkers: true))
            } else {
                ScopeStopButton(scope: .session(id, includesWorkers: true), title: title)
                    .simultaneousGesture(TapGesture().onEnded { dismiss() })
            }
        case .all, .workers:
            EmptyView()
        }
    }

    @ViewBuilder
    private func section(_ kind: WorkerActivity.Kind, _ entries: [WorkerActivity.Entry]) -> some View {
        Text(kind.title).font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.secondary).padding(.top, 4)
        if entries.isEmpty {
            Text(String(localized: "Keine laufenden \(kind.title)", bundle: .main))
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
        } else {
            ForEach(entries) { row($0) }
        }
    }

    private func row(_ entry: WorkerActivity.Entry) -> some View {
        WorkerActivityRow(entry: entry, open: {
            dismiss()
            activity.open(entry)
        }, openReport: entry.hasReport ? entry.parentID.map { parent in {
            dismiss()
            activity.openSession(parent)
        } } : nil)
    }
}
