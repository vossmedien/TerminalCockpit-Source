import CompanionAPI
import SwiftUI
import UIKit

/// The conversation with the orchestrator, and nothing but it. Mode, quota, pause, schedules and
/// open decisions are one tap away on the pill in its head.
struct OrchestratorView: View {
    @Environment(CompanionSync.self) private var sync
    @Environment(CompanionCommands.self) private var commands
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var sentMessageID: UUID?
    @State private var keyboardMessageID: UUID?
    @State private var showsInfo = false
    @State private var draft = ""
    @FocusState private var isComposing: Bool

    var body: some View {
        Group {
            if let orchestrator = sync.orchestrator, orchestrator.isEnabled {
                content(orchestrator)
            } else {
                ContentUnavailableView(
                    "Orchestrierung ist auf dem Mac aus", systemImage: "point.3.connected.trianglepath.dotted",
                    description: Text("Schalte sie im Cockpit auf dem Mac ein, um hier mit ihr zu sprechen."),
                )
            }
        }
        .background(AppBackground())
        .conversationChrome(onFill: Theme.onPaper)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { modePill }
        }
        .sheet(isPresented: $showsInfo) {
            OrchestratorInfoSheet().presentationDetents([.large])
        }
    }

    private var modePill: some View {
        Button { showsInfo = true } label: {
            Label(sync.orchestrator?.mode.title ?? String(localized: "Orchestrator"), systemImage: "circle.fill")
                .font(.subheadline.weight(.bold)).labelStyle(ModePillLabelStyle())
        }
        .accessibilityLabel("Betriebsart, Kontingent und Pause")
        .accessibilityIdentifier("orchestrator.info")
    }

    private func content(_ orchestrator: CompanionOrchestratorSnapshot) -> some View {
        VStack(spacing: 0) {
            if !typeSize.isAccessibilitySize {
                header
            }
            // A partial read is the normal case (older entries may be missing) and says nothing new;
            // only a missing one is worth the space.
            if let observation = orchestrator.observation, observation.state == .unavailable {
                orchestrationReadNotice(observation)
            }
            chat
            OrchestratorComposer(
                recipient: .orchestrator,
                draft: $draft,
                isComposing: $isComposing,
            ) { id, dismissedKeyboard in
                sentMessageID = id
                keyboardMessageID = dismissedKeyboard ? id : nil
            }
        }
    }

    private var header: some View {
        ConversationHeader(title: String(localized: "Orchestrator"), fill: Theme.paper, onFill: Theme.onPaper) {
            EmptyView()
        }
    }

    private func orchestrationReadNotice(_ observation: CompanionObservation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Orchestrator-Stand gerade nicht verfügbar", systemImage: "wifi.exclamationmark")
                .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.paper)
            Text(observation
                .detail ?? "Der Mac behält bisherige Nachrichten, bis eine neue Originalantwort gelesen werden kann.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal).padding(.vertical, 10)
        .background(Theme.surface)
    }

    /// The composer sits below the scroll view, not in its safe-area inset: content scrolling under
    /// the field took its double tap and long press, so selecting and pasting did not work.
    private var chat: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if typeSize.isAccessibilitySize {
                        header
                    }
                    OrchestratorChatMessages(lines: chatLines, takeOver: { draft = $0; isComposing = true })
                }
                .padding(.horizontal, typeSize.isAccessibilitySize ? 0 : 16)
                .padding(.vertical, 12)
            }
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await sync.refresh() }
            .onChange(of: sentMessageID) { _, id in
                guard let id else { return }
                withAnimation(.snappy) {
                    scroll.scrollTo(ChatLine.scrollTarget(for: id, in: chatLines), anchor: .bottom)
                }
            }
            .onChange(of: commands.outbox.last?.plannedCommandID) { _, id in
                // A dictation or the sheet sent it, not this field.
                if let id, chatLines.contains(where: { $0.messageID == id }) {
                    sentMessageID = id
                }
            }
            .onChange(of: newestAnswerToThisPhone) { _, id in
                guard let id else { return }
                withAnimation(.snappy) { scroll.scrollTo(id, anchor: .bottom) }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                guard let keyboardMessageID else { return }
                scroll.scrollTo(ChatLine.scrollTarget(for: keyboardMessageID, in: chatLines), anchor: .bottom)
                self.keyboardMessageID = nil
            }
        }
    }

    /// The sent message keeps its place, so its answer lands below the composer and reads as none.
    /// Only what this phone is waiting for moves the view; other lines leave a reader where they are.
    private var newestAnswerToThisPhone: ChatLine.RowID? {
        let asked = Set(commands.outbox.map(\.plannedCommandID))
        return chatLines.last { line in
            guard case let .mirrored(message) = line, let request = message.inReplyTo else { return false }
            return message.role == .coordinator && asked.contains(request)
        }?.id
    }

    /// The mirrored conversation plus what this iPhone sent and the Mac has not mirrored yet. Reports
    /// and notices are in the dashboard, so the answers stay readable here.
    private var chatLines: [ChatLine] {
        let mirrored = CompanionChatRetention.visibleMirrors(
            sync.sortedChat.filter { $0.targetBinding == nil && $0.projectRequest == nil },
        ).filter { !$0.isInformational }
        // A verdict can arrive before the chat record. Keep the words until that exact mirror exists.
        let local = commands.outbox.filter {
            !$0.isProjectChat && sync.chat[$0.plannedCommandID].map($0.matches) != true
        }
        return (mirrored.map(ChatLine.mirrored) + local.map(ChatLine.local)).sorted { $0.date < $1.date }
    }

    /// The Mac adds where it stored a picture; on the phone the thumbnail says that already. Only
    /// the note goes, the words around it stay; a message that was only a picture says so.
    static func withoutImageNote(_ text: String) -> String {
        var rest = text
        while let start = rest.range(of: CompanionCommand.imageNotePrefix) {
            let end = rest[start.upperBound...].firstIndex(of: "]").map { rest.index(after: $0) } ?? rest.endIndex
            rest.removeSubrange(start.lowerBound ..< end)
        }
        let trimmed = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty && text.contains(CompanionCommand.imageNotePrefix)
            ? String(localized: "Bild gesendet") : trimmed
    }
}

private struct ModePillLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.font(.system(size: 8)).foregroundStyle(Theme.done)
            configuration.title
        }
    }
}

extension CompanionOrchestrationMode {
    var title: String {
        switch self {
        case .observe: String(localized: "Beobachten")
        case .suggest: String(localized: "Vorschlagen")
        case .steer: String(localized: "Steuern")
        }
    }
}
