import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

/// One supervised project as a row with fixed columns: name, honest status, current step and
/// actions. Goal, last assessment and subagents fold out with the disclosure button.
struct OrchestrationProjectCard: View {
    let task: OrchestrationTask
    let projectName: String
    let lastDecision: OrchestrationDecision?
    let accountName: String?
    let open: (() -> Void)?
    let switchAccount: (() -> Void)?
    var nativeGoalStatus: String?
    var resumeGoal: (() -> Void)?
    var isQuotaPaused = false
    /// What the session does right now, the same status the sidebar and canvas show.
    var liveStatus: SessionStatus?
    /// The orchestrator's status as far as it still holds; a decision the user answered does not.
    var judgedStatus: OrchestrationTaskStatus?
    /// Workers this session handed work to.
    var workers: [OrchestrationWorker] = []
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            HStack(alignment: .firstTextBaseline, spacing: CockpitSpacing.medium) {
                Text(projectName).font(.headline).lineLimit(1).frame(width: 170, alignment: .leading)
                    .help(projectName)
                statusLabel.frame(width: 150, alignment: .leading)
                Text(task.snapshot.currentStep ?? task.source.goal)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(isExpanded ? nil : 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                actions
            }
            if !workers.isEmpty {
                OrchestrationWorkerChips(workers: workers).padding(.leading, 170 + CockpitSpacing.medium)
            }
            if let blocker = task.snapshot.blocker {
                Label(blocker.summary, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).lineLimit(isExpanded ? nil : 1)
                    .padding(.leading, 170 + CockpitSpacing.medium)
            }
            if isExpanded {
                OrchestrationProjectDetails(
                    task: task, lastDecision: lastDecision, accountName: accountName, switchAccount: switchAccount,
                )
                .padding(.leading, 170 + CockpitSpacing.medium)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "\(projectName), \(status.title)", bundle: .main))
    }

    private var statusLabel: some View {
        SessionStatusLabel(status: status, font: .callout.weight(.medium))
            .help(OrchestrationProjectStatus.hint(task: task, live: liveStatus, isQuotaPaused: isQuotaPaused)
                ?? status.title)
    }

    private var actions: some View {
        HStack(spacing: 6) {
            if ["paused", "usageLimited"].contains(nativeGoalStatus ?? ""), let resumeGoal {
                Button(
                    String(localized: "Goal fortsetzen", bundle: .main),
                    systemImage: "play.fill",
                    action: resumeGoal,
                )
                .buttonStyle(.borderedProminent).tint(.orange)
            }
            if let open {
                Button(String(localized: "Öffnen", bundle: .main), action: open)
            }
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { isExpanded.toggle() }
            } label: {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
            .accessibilityLabel(isExpanded
                ? String(localized: "Details ausblenden", bundle: .main) : String(
                    localized: "Details zeigen",
                    bundle: .main,
                ))
        }
        .controlSize(.small).fixedSize()
    }

    private var status: SessionStatus {
        OrchestrationProjectStatus.status(task: task, live: liveStatus, judged: judgedStatus)
    }
}

/// Goal, the latest assessment, account and subagents of a project.
struct OrchestrationProjectDetails: View {
    let task: OrchestrationTask
    let lastDecision: OrchestrationDecision?
    let accountName: String?
    let switchAccount: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            detail(String(localized: "Ziel", bundle: .main), task.source.goal)
            if let lastDecision {
                detail(
                    String(
                        localized: "Einschätzung \(lastDecision.createdAt.formatted(date: .omitted, time: .shortened))",
                        bundle: .main,
                    ),
                    lastDecision.reason,
                )
            }
            HStack(spacing: CockpitSpacing.medium) {
                let model = [task.snapshot.model, task.snapshot.reasoningEffort].compactMap(\.self)
                    .joined(separator: " · ")
                if !model.isEmpty {
                    Label(model, systemImage: "cpu").font(.caption).foregroundStyle(.secondary)
                }
                if let switchAccount, let accountName {
                    Button(accountName, systemImage: "person.crop.circle", action: switchAccount)
                        .buttonStyle(.borderless).font(.caption)
                        .help(String(localized: "Modell/Anbieter dieser Session wechseln", bundle: .main))
                }
            }
            if let subagents = task.snapshot.subagents, !subagents.items.isEmpty {
                OrchestrationSubagentSection(
                    subagents: subagents, isFresh: task.snapshot.isFresh, sessionID: task.responsibleSession?.sessionID,
                )
            }
            if !task.snapshot.isFresh {
                let captured = task.snapshot.capturedAt.formatted(date: .omitted, time: .shortened)
                Text(String(localized: "Stand \(captured), wird aktualisiert", bundle: .main))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .transition(.opacity)
    }

    private func detail(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            CockpitMarkdownView(text).font(.callout)
        }
    }
}
