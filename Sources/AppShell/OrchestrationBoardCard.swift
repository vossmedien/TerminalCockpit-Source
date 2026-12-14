import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

/// One supervised project on the board: name, current step, model, live status and age. The same
/// data as the row card; details open in a popover, actions sit in a menu.
struct OrchestrationBoardCard: View {
    let card: OrchestrationProjectCard
    @State private var showsDetails = false

    private var task: OrchestrationTask {
        card.task
    }

    private var status: SessionStatus {
        OrchestrationProjectStatus.status(task: task, live: card.liveStatus, judged: card.judgedStatus)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(card.projectName).font(.headline).lineLimit(1)
                Spacer(minLength: 4)
                menu
            }
            Text(task.snapshot.currentStep ?? task.source.goal)
                .font(.callout).foregroundStyle(.secondary).lineLimit(2)
            if let model = task.snapshot.model {
                Text(model).font(.caption.monospaced()).padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.quaternary.opacity(0.8), in: RoundedRectangle(cornerRadius: 6))
            }
            if let blocker = task.snapshot.blocker {
                Label(blocker.summary, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
            if !card.workers.isEmpty {
                OrchestrationWorkerChips(workers: card.workers)
            }
            HStack(spacing: 6) {
                SessionStatusLabel(status: status, font: .caption.weight(.medium))
                Spacer(minLength: 4)
                Text(task.snapshot.capturedAt, style: .relative).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture { showsDetails = true }
        .cockpitPopover(isPresented: $showsDetails, arrowEdge: .trailing) {
            OrchestrationProjectDetails(
                task: task, lastDecision: card.lastDecision, accountName: card.accountName,
                switchAccount: card.switchAccount,
            )
            .padding(16).frame(width: 380)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "\(card.projectName), \(status.title)", bundle: .main))
    }

    private var menu: some View {
        Menu {
            if let open = card.open {
                Button(
                    String(localized: "Session öffnen", bundle: .main),
                    systemImage: "arrow.up.forward.app",
                    action: open,
                )
            }
            if ["paused", "usageLimited"].contains(card.nativeGoalStatus ?? ""), let resume = card.resumeGoal {
                Button(String(localized: "Goal fortsetzen", bundle: .main), systemImage: "play.fill", action: resume)
            }
            Button(String(localized: "Details", bundle: .main), systemImage: "info.circle") { showsDetails = true }
            if let switchAccount = card.switchAccount {
                Divider()
                Button(
                    String(localized: "Modell/Anbieter wechseln …", bundle: .main),
                    systemImage: "arrow.triangle.swap",
                    action: switchAccount,
                )
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(String(localized: "Aktionen für \(card.projectName)", bundle: .main))
    }
}
