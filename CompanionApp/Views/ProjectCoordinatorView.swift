import CompanionAPI
import SwiftUI

/// A project is its conversation: the lead's state in the head, the talk right below it, and the
/// lead's pause in the bar. All state is selected by the Mac's stable project ID, including a
/// retained old lead's history. Packages, contacts and diagnosis are in the dashboard.
struct ProjectCoordinatorView: View {
    let projectID: UUID
    @Environment(CompanionSync.self) private var sync
    @Environment(CompanionCommands.self) private var commands
    @Environment(CompanionRouter.self) private var router
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var quote: String?
    @State private var sentID: UUID?
    @State private var draft = ""
    @State private var confirmation: PendingAction?
    @FocusState private var isComposing: Bool

    private var project: CompanionProjectCoordinationSnapshot? {
        sync.orchestrator?.projects?.first { $0.id == projectID }
    }

    private var recipient: CompanionRecipient {
        .lead(projectID)
    }

    var body: some View {
        Group {
            if let project {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    content(project, now: context.date)
                }
            } else {
                ContentUnavailableView("Projektbindung nicht verfügbar", systemImage: "link.badge.plus")
            }
        }
        .background(AppBackground())
        .conversationChrome(onFill: sync.onFill(of: recipient))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let lead = leadSession {
                    Button(lead.isPaused ? "Fortsetzen" : "Anhalten") {
                        confirmation = PendingAction(
                            action: lead.isPaused ? .resumeSession : .pauseSession,
                            session: lead,
                        )
                    }
                    .font(.subheadline.weight(.bold))
                    .accessibilityLabel(lead.isPaused ? "Lead fortsetzen" : "Lead anhalten")
                    .accessibilityIdentifier("project.lead.pause")
                }
            }
        }
        .sheet(item: $confirmation) { ConfirmationCard(action: $0).presentationDetents([.medium]) }
    }

    /// The lead as the Mac observes it right now; a stale or foreign binding offers no pause.
    private var leadSession: CompanionSessionSnapshot? {
        guard sync.canSteer, let binding = project?.coordinator, let session = sync.sessions[binding.sessionID],
              session.binding?.matches(binding, now: Date()) == true else { return nil }
        return session
    }

    private func content(_ project: CompanionProjectCoordinationSnapshot, now: Date) -> some View {
        VStack(spacing: 0) {
            if !typeSize.isAccessibilitySize {
                header(project, now: now)
            }
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if typeSize.isAccessibilitySize {
                            header(project, now: now)
                        }
                        OrchestratorChatMessages(
                            lines: chatLines(project), fill: sync.fill(of: recipient),
                            onFill: sync.onFill(of: recipient),
                            onReply: { quote = $0 }, takeOver: { draft = $0; isComposing = true },
                        )
                        ForEach(Self.leadQuestions(
                            project, sessions: sync.sessions, questions: commands.openQuestions(now: now), now: now,
                        )) { question in
                            QuestionCard(question: question) { router.answeringQuestionID = question.questionID }
                        }
                    }
                    .padding(.horizontal, typeSize.isAccessibilitySize ? 0 : 16).padding(.vertical, 12)
                }
                .defaultScrollAnchor(.bottom)
                .scrollDismissesKeyboard(.interactively)
                .refreshable { await sync.refresh() }
                .onChange(of: sentID) { _, id in
                    if let id {
                        withAnimation(.snappy) {
                            scroll.scrollTo(ChatLine.scrollTarget(for: id, in: chatLines(project)), anchor: .bottom)
                        }
                    }
                }
                .onChange(of: chatLines(project).last?.id, initial: true) { _, id in
                    if let id {
                        withAnimation(.snappy) { scroll.scrollTo(id, anchor: .bottom) }
                    }
                }
            }
            OrchestratorComposer(
                recipient: recipient, draft: $draft, isComposing: $isComposing, projectReplyQuote: $quote,
                onSend: { id, _ in sentID = id },
            )
        }
    }

    private func header(_ project: CompanionProjectCoordinationSnapshot, now: Date) -> some View {
        ConversationHeader(title: project.title, fill: sync.fill(of: recipient), onFill: sync.onFill(of: recipient)) {
            Text(verbatim: sync.leadStatus(of: project, now: now)).font(.subheadline.weight(.bold))
                .accessibilityIdentifier("project.lead.status")
            if !isComposing {
                ForEach(sessions(in: project).prefix(3), id: \.sessionID) { session in
                    Button { router.openedSessionID = session.sessionID } label: { sessionLine(session) }
                        .buttonStyle(.plain)
                }
            }
        }
    }

    private func sessions(in project: CompanionProjectCoordinationSnapshot) -> [CompanionSessionSnapshot] {
        sync.sortedSessions.filter { $0.group == project.title && $0.isRunning }
    }

    private func sessionLine(_ session: CompanionSessionSnapshot) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: session.headline).font(.subheadline.weight(.bold)).compactLine()
            Text(verbatim: session.progressLine).font(.subheadline.weight(.medium)).compactLine()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 44)
        .overlay(alignment: .top) { Rectangle().fill(Theme.onColor.opacity(0.2)).frame(height: 1) }
        .contentShape(Rectangle())
    }

    /// Question names are presentation only; the currently observed original lead supplies the route.
    static func leadQuestions(
        _ project: CompanionProjectCoordinationSnapshot, sessions: [UUID: CompanionSessionSnapshot],
        questions: [CompanionQuestion], now: Date,
    ) -> [CompanionQuestion] {
        guard let binding = project.chatTarget(now: now),
              project.assignment?.assignmentID == binding.leadBindingID,
              let session = sessions[binding.sessionID], session.sessionID == binding.sessionID,
              session.sourceAccountID == binding.accountID, session.sourceThreadID == binding.threadID,
              session.binding?.matches(binding, now: now) == true else { return [] }
        return questions.filter { $0.sessionID == binding.sessionID }
    }

    private func chatLines(_ project: CompanionProjectCoordinationSnapshot) -> [ChatLine] {
        let mirrored = sync.sortedChat.filter {
            ($0.targetBinding?.projectID ?? $0.projectRequest?.projectID) == projectID
                && ($0.targetBinding?.projectPath ?? $0.projectRequest?.projectPath) == project.projectPath
        }
        let local = commands.outbox.filter { entry in
            entry.projectID == projectID
                && (entry.targetBinding?.projectPath ?? entry.projectRequest?.projectPath) == project.projectPath
                && !mirrored.contains(where: { $0.messageID == entry.plannedCommandID && entry.matches($0) })
        }
        return (mirrored.map(ChatLine.mirrored) + local.map(ChatLine.local)).sorted { $0.date < $1.date }
    }
}
