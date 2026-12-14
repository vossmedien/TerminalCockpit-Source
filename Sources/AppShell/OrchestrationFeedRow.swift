import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

/// The timeline of one project: a header that folds, then one summary line per entry.
struct OrchestrationFeedGroupView: View {
    let group: OrchestrationFeedGroup
    let now: Date
    let controller: OrchestrationController
    let projectName: (OrchestrationTaskID) -> String
    /// Only the newest projects start open, so the timeline reads as an overview.
    var startsCollapsed = false
    @State private var collapsedByUser: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { collapsedByUser = !isCollapsed }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    Text(group.title).font(.headline)
                    Text(group.entries.count.formatted()).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    Text(group.latest.formatted(date: .omitted, time: .shortened))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isCollapsed
                ? String(localized: "eingeklappt", bundle: .main) : String(localized: "ausgeklappt", bundle: .main))
            if !isCollapsed {
                VStack(spacing: 0) {
                    ForEach(Array(group.entries.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 {
                            Divider().padding(.leading, 40)
                        }
                        row(entry)
                    }
                }
                .background(
                    .quaternary.opacity(0.3),
                    in: RoundedRectangle(cornerRadius: CockpitRadius.tile, style: .continuous),
                )
            }
        }
    }

    private var isCollapsed: Bool {
        collapsedByUser ?? startsCollapsed
    }

    @ViewBuilder
    private func row(_ entry: OrchestrationFeedEntry) -> some View {
        switch entry {
        case let .thread(thread, repeats):
            OrchestrationFeedRow(
                thread: thread, repeats: repeats, now: now, projectName: projectName(thread.taskID),
                controller: controller,
            )
        case let .event(event):
            OrchestrationEventRow(event: event).padding(.horizontal, 12).padding(.vertical, 8)
        }
    }
}

/// One entry as a single line with kind, summary, honest status and time; the whole
/// conversation with replies opens below it.
struct OrchestrationFeedRow: View {
    let thread: OrchestrationFeedThread
    let repeats: Int
    let now: Date
    let projectName: String
    let controller: OrchestrationController
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { isExpanded.toggle() }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    OrchestrationKindIcon(kind: thread.root.actionKind, state: thread.root.deliveryState)
                        .scaleEffect(0.8).frame(width: 24)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    Text(thread.summary).font(.callout).lineLimit(1).truncationMode(.tail)
                        .foregroundStyle(thread.isBareObservation ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if repeats > 1 {
                        Text(verbatim: "×\(repeats)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    OrchestrationThreadStatusBadge(
                        status: OrchestrationThreadStatus.of(thread, now: now), projectName: projectName, now: now,
                    )
                    .frame(width: 210, alignment: .leading)
                    Text(thread.lastActivity.formatted(date: .omitted, time: .shortened))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(
                            width: 40,
                            alignment: .trailing,
                        )
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .padding(.horizontal, 12).padding(.vertical, 8).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(thread.summary)
            .accessibilityHint(isExpanded
                ? String(localized: "Details ausblenden", bundle: .main) : String(
                    localized: "Details zeigen",
                    bundle: .main,
                ))
            if isExpanded {
                OrchestrationThreadView(thread: thread, now: now, projectName: projectName, controller: controller)
                    .padding(.horizontal, 12).padding(.bottom, 12)
                    .transition(.opacity)
            }
        }
    }
}
