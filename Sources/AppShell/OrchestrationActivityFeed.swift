import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

/// What happened, grouped by project: one summary line per entry, details on demand. "Wichtig"
/// keeps what needs the user or changed something; "Alle" adds observations, folded when they repeat.
struct OrchestrationActivityFeed: View {
    let controller: OrchestrationController
    let projectName: (OrchestrationTaskID) -> String
    var project: String?
    @State private var showsEverything = false
    @State private var groupLimit = 6
    /// One clock for the whole feed, so waiting times and timeouts move on while it is visible.
    @State private var now = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            HStack {
                OrchestrationSectionHeader(title: String(localized: "Verlauf", bundle: .main), count: nil)
                Spacer()
                Picker(String(localized: "Einträge", bundle: .main), selection: $showsEverything) {
                    Text(String(localized: "Wichtig", bundle: .main)).tag(false)
                    Text(String(localized: "Alle", bundle: .main)).tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if groups.isEmpty {
                Text(showsEverything
                    ? String(localized: "Noch keine Einträge.", bundle: .main)
                    : String(localized: "Noch nichts Wichtiges passiert.", bundle: .main))
                    .font(.callout).foregroundStyle(CockpitSignal.secondary).padding(.vertical, CockpitSpacing.small)
            }
            ForEach(Array(groups.prefix(groupLimit).enumerated()), id: \.element.id) { index, group in
                OrchestrationFeedGroupView(
                    group: group, now: now, controller: controller, projectName: projectName,
                    startsCollapsed: index >= 2,
                )
            }
            if groups.count > groupLimit {
                Button(String(localized: "Weitere Projekte zeigen", bundle: .main)) { groupLimit += 6 }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
        }
        .task {
            // Abfrageschleife: 60 s Takt, nur solange die Ansicht sichtbar ist; Ablösung wäre eine Minutenzeitleiste von SwiftUI.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                now = Date()
            }
        }
    }

    private var groups: [OrchestrationFeedGroup] {
        let threads = OrchestrationFeedThread.threads(
            from: controller.state.journal, chat: controller.chatMessages, includeAll: showsEverything,
        )
        .filter { project == nil || projectName($0.taskID) == project }
        return OrchestrationFeedGroup.groups(
            threads: threads,
            events: project == nil
                ? OrchestrationChatMessage.foldingWatchdogRuns(controller.chatMessages)
                + CockpitJev.shared.timelineEvents(includeAll: showsEverything) : [],
            cockpitTitle: String(localized: "Cockpit", bundle: .main), projectName: projectName,
        )
    }
}

/// One conversation: the entry, replies indented below it, its honest state and a reply field.
struct OrchestrationThreadView: View {
    let thread: OrchestrationFeedThread
    var now = Date()
    let projectName: String
    let controller: OrchestrationController
    @Environment(\.orchestrationOpenSession) private var openSession
    @State private var isReplying = false

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            OrchestrationDecisionRow(decision: thread.root, projectName: projectName)
            ForEach(thread.replies, id: \.actionID) { reply in
                OrchestrationDecisionRow(decision: reply, projectName: projectName).threaded()
            }
            ForEach(thread.chat) { message in
                OrchestrationThreadChatRow(message: message, perform: perform).threaded()
            }
            HStack(spacing: CockpitSpacing.medium) {
                OrchestrationThreadStatusBadge(
                    status: OrchestrationThreadStatus.of(thread, now: now), projectName: projectName, now: now,
                )
                Spacer()
                if !isReplying {
                    Button(String(localized: "Antworten", bundle: .main), systemImage: "arrowshape.turn.up.left") {
                        isReplying = true
                    }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle()).font(.callout)
                }
            }
            .padding(.leading, 40)
            if isReplying {
                OrchestrationThreadReply(
                    thread: thread, projectName: projectName, controller: controller, close: { isReplying = false },
                )
                .padding(.leading, 40)
            }
        }
    }

    /// Buttons in the orchestrator's answer: a reply stays in this thread, a session opens.
    private func perform(_ action: CockpitMarkdownAction) {
        switch action.kind {
        case let .reply(text):
            Task {
                await OrchestrationThreadReply.deliver(
                    text, to: .orchestrator, thread: thread, projectName: projectName, controller: controller,
                )
            }
        case let .openSession(name):
            openSession?(name)
        }
    }
}

extension View {
    /// Indents a reply under its entry with a thread line.
    func threaded() -> some View {
        padding(.leading, 40)
            .overlay(alignment: .leading) {
                Capsule().fill(CockpitSignal.trackOff).frame(width: 2).padding(.leading, 13)
            }
    }
}
