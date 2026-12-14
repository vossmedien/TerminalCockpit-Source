import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

/// Live view into what one native subagent was asked to do and is doing right now, or into what a
/// background shell or monitor wrote.
struct SubagentTranscriptView: View {
    let target: SubagentViewerTarget
    @Environment(\.orchestrationController) private var controller
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workerActivity) private var activity
    @State private var transcript: OrchestrationSubagentTranscript?
    @State private var failure: String?
    @State private var stopFailure: String?
    @State private var isStopping = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(CockpitSpacing.large)
            Divider()
            // Fills the sheet, so an empty state cannot pull the header to the middle.
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(minWidth: 620, idealWidth: 760, minHeight: 480, idealHeight: 640)
        .task(id: target.id) { await refreshLoop() }
    }

    private var header: some View {
        let facts = facts
        return HStack(alignment: .top, spacing: CockpitSpacing.medium) {
            VStack(alignment: .leading, spacing: CockpitSpacing.small) {
                SubagentDetailHeader(title: target.child.displayTitle, facts: facts)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(facts.accessibilityLabel(title: target.child.displayTitle, now: Date()))
                if let transcript {
                    Text(String(
                        localized: "Aktualisiert \(transcript.capturedAt.formatted(date: .omitted, time: .standard))",
                        bundle: .main,
                    ))
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
                }
                if let stopFailure {
                    Label(stopFailure, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(CockpitSignal.actionText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: CockpitSpacing.small) {
                if canStop {
                    Button {
                        Task { await stopActiveWork() }
                    } label: {
                        Label(String(localized: "Aktive Arbeit stoppen", bundle: .main), systemImage: "stop.fill")
                            .foregroundStyle(isStopping ? CockpitSignal.secondary : CockpitSignal.actionText)
                    }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .disabled(isStopping)
                    .help(String(localized: "Unterbricht nur den aktuellen Turn dieses Subagenten.", bundle: .main))
                }
                Button(String(localized: "Schließen", bundle: .main), systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly).buttonStyle(CockpitIconButtonStyle())
                    .help(String(localized: "Schließen", bundle: .main))
                    .keyboardShortcut(.cancelAction)
            }
            .fixedSize()
        }
    }

    /// What the header says, from what the viewer already holds: the item, the native child, the
    /// session list's title of the session it runs in.
    private var facts: SubagentDetailFacts {
        .init(
            target: target, live: item, transcript: transcript,
            sessionTitle: activity.entries(forSession: target.sessionID)
                .first { $0.sessionID == target.sessionID && $0.kind != .worker }?.requester,
        )
    }

    @ViewBuilder
    private var content: some View {
        if let run = item, run.kind == .workflow {
            workflowAgents(of: run)
        } else if let transcript, !transcript.entries.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: CockpitSpacing.small) {
                        ForEach(transcript.entries) { entry in
                            if entry.id == SessionBackgroundTranscript.outputEntryID {
                                Text(String(localized: "Letzte Ausgabe", bundle: .main))
                                    .font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.secondary)
                            }
                            SubagentTranscriptEntryRow(
                                entry: entry, expanded: entry.id == SessionBackgroundTranscript.outputEntryID,
                                outcome: entry.id == SessionBackgroundTranscript.outputEntryID ? facts.state : nil,
                            )
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(CockpitSpacing.large)
                }
                .onChange(of: transcript.entries.count) { proxy.scrollTo("end", anchor: .bottom) }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            }
        } else if let failure {
            CockpitSignalEmptyState(
                String(localized: "Verlauf nicht lesbar", bundle: .main),
                systemImage: "exclamationmark.triangle", message: failure,
            )
        } else if transcript != nil, let item, !item.isAgent {
            CockpitSignalEmptyState(
                String(localized: "Noch keine Ausgabe", bundle: .main), systemImage: "text.alignleft",
                message: item.isRunning
                    ? String(localized: "Der Prozess hat noch nichts geschrieben.", bundle: .main)
                    : String(localized: "Für diesen Prozess ist keine Ausgabe gespeichert.", bundle: .main),
            )
        } else if transcript != nil {
            CockpitSignalEmptyState(
                String(localized: "Noch keine Schritte", bundle: .main), systemImage: "hourglass",
            )
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var isActive: Bool {
        transcript.map { $0.isTurnActive || $0.status == "active" } ?? target.child.isActive
    }

    private var canStop: Bool {
        item == nil && transcript?.isTurnActive == true && controller != nil
    }

    private func refreshLoop() async {
        // Abfrageschleife: 3 s bei aktivem Turn, sonst 15 s, nur solange die Ansicht offen ist (Transkriptdatei ohne Ereignis); endet mit dem Schließen.
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(isActive ? 3 : 15))
        }
    }

    /// A Claude subagent, shell, monitor or workflow run as currently known, else as it was when
    /// opened. Read from the monitor itself: the refresh loop's copy of this view keeps the
    /// environment of the moment it started.
    private var item: SessionBackgroundWork.Item? {
        let current = ClaudeActivityMonitor.shared.details[target.sessionID]?.items.first {
            $0.id == target.child.threadID
        }
        return (current ?? target.item).flatMap { SessionBackgroundTranscript.readsItself($0) ? $0 : nil }
    }

    /// A workflow run's agents; each opens its own transcript.
    private func workflowAgents(of run: SessionBackgroundWork.Item) -> some View {
        let agents = ClaudeActivityMonitor.shared.details[target.sessionID]?.items.filter { $0.parentID == run.id }
            ?? []
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: CockpitSpacing.medium) {
                if agents.isEmpty {
                    Text(String(localized: "Noch keine Schritte", bundle: .main))
                        .foregroundStyle(CockpitSignal.secondary)
                }
                ForEach(agents) { SubagentRow(child: .init(item: $0), sessionID: target.sessionID) }
            }
            .padding(CockpitSpacing.large)
        }
    }

    private func refresh() async {
        if let item {
            transcript = await SessionBackgroundTranscript.read(item)
            failure = transcript == nil ? String(localized: "Die Datei ist nicht lesbar.", bundle: .main) : nil
            return
        }
        guard let controller else {
            failure = String(localized: "Die Orchestrierung ist nicht verbunden.", bundle: .main)
            return
        }
        do {
            transcript = try await controller.subagentTranscript(
                sessionID: target.sessionID, childThreadID: target.child.threadID,
            )
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func stopActiveWork() async {
        guard let controller else { return }
        isStopping = true
        defer { isStopping = false }
        do {
            let interrupted = try await controller.interruptSubagent(
                sessionID: target.sessionID, childThreadID: target.child.threadID,
            )
            stopFailure = interrupted ? nil : String(
                localized: "Dieser Subagent hat keinen aktiven Turn mehr.", bundle: .main,
            )
            await refresh()
        } catch {
            stopFailure = error.localizedDescription
        }
    }
}
