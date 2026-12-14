import CompanionAPI
import SwiftUI
import UIKit

/// One session: what it does and what it needs first, its goal, the last messages and its field
/// below. A message goes out directly, pausing keeps its confirmation card. Steps, history and
/// figures are in the dashboard.
struct SessionDetailView: View {
    let sessionID: UUID
    @Environment(CompanionSync.self) private var sync
    @Environment(\.dismiss) private var dismiss
    @State private var selection: SessionDetailSelectionState
    @FocusState private var isComposing: Bool
    @Environment(CompanionCommands.self) private var commands
    @Environment(CompanionRouter.self) private var router
    @State private var isSending = false
    @State private var sendProblem: String?
    @State private var keyboardIsOpen = false

    init(sessionID: UUID) {
        self.sessionID = sessionID
        _selection = State(initialValue: SessionDetailSelectionState(sessionID: sessionID))
    }

    var body: some View {
        VStack(spacing: 0) {
            ProjectSessionSelection(
                sessions: Array(sync.sessions.values), currentSessionID: selection.sessionID,
                project: nil, select: { switchSession(to: $0.sessionID) },
            ).padding(.horizontal).frame(maxWidth: .infinity, alignment: .leading)
            if let session = sync.sessions[selection.sessionID] {
                content(session)
            } else {
                ContentUnavailableView("Session nicht mehr vorhanden", systemImage: "rectangle.slash")
            }
        }
        .background(AppBackground())
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Fertig") { dismiss() } } }
        .onChange(of: sessionID) { _, target in switchSession(to: target) }
        .sheet(item: $selection.confirmation) { ConfirmationCard(action: $0).presentationDetents([.medium]) }
        .sheet(item: $selection.answering) { question in
            // The live record, so a new page under the same ID reaches the open sheet.
            let live = sync.questions[question.questionID]
            AnswerSheet(question: live?.sessionID == question.sessionID ? live ?? question : question)
                .id(question.questionID + question.sessionID.uuidString)
                .presentationDetents([.medium, .large])
        }
    }

    private func content(_ session: CompanionSessionSnapshot) -> some View {
        VStack(spacing: 0) {
            details(session)
            composer(session)
        }
        .navigationTitle(session.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .id(session.sessionID)
        .task(id: session.sessionID) {
            // "Nachricht" on a card opens the session ready to write.
            guard router.composesInSession else { return }
            router.composesInSession = false
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, selection.sessionID == session.sessionID else { return }
            isComposing = true
        }
    }

    /// Composer below the scroll view, not in its inset, so the field keeps its own gestures.
    private func details(_ session: CompanionSessionSnapshot) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header(session)
                    // What the session needs from the user comes first, answerable right here.
                    ForEach(
                        commands.openQuestions().filter { $0.sessionID == session.sessionID },
                        id: \.questionID,
                    ) { question in
                        QuestionCard(question: question, opensSession: false) {
                            guard selection.sessionID == question.sessionID else { return }
                            selection.answering = question
                        }
                    }
                    pauseButton(session)
                    goal(session)
                    SessionTimelineView(session: session) { reply(to: $0, sessionID: session.sessionID) }
                    DashboardLink(title: "Schritte, Verlauf und Aktivität im Dashboard", page: "leitstand")
                }
                .padding(.horizontal)
                .padding(.bottom, 20)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: selection.scrollInstruction) { _, id in
                // Scrolling while the keyboard closes took the sheet's navigation bar with it.
                guard let id, !keyboardIsOpen else { return }
                withAnimation(.snappy) { scroll.scrollTo("command:\(id.uuidString)", anchor: .bottom) }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                keyboardIsOpen = true
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                keyboardIsOpen = false
                guard let id = selection.scrollInstruction else { return }
                scroll.scrollTo("command:\(id.uuidString)", anchor: .bottom)
            }
        }
    }

    @ViewBuilder
    private func goal(_ session: CompanionSessionSnapshot) -> some View {
        if let goal = session.goal, goal.count > (session.shortGoal?.count ?? 0) + 5 {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.snappy) { selection.showsGoal.toggle() }
                } label: {
                    HStack {
                        Label("Ziel", systemImage: "target").font(.subheadline.weight(.semibold))
                        Spacer()
                        Image(systemName: selection.showsGoal ? "chevron.up" : "chevron.down")
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                Text(goal).font(.footnote).foregroundStyle(.secondary).lineLimit(selection.showsGoal ? nil : 3)
                    .textSelection(.enabled)
            }
            .surfaceCard()
        }
    }

    /// Answers one reply of the session: its start is quoted, so the agent knows what it refers to.
    private func reply(to text: String, sessionID: UUID) {
        guard selection.sessionID == sessionID else { return }
        let excerpt = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let short = excerpt.count > 90 ? excerpt.prefix(90) + "…" : Substring(excerpt)
        selection.draft = "Zu „\(short)“: " + selection.draft
        isComposing = true
    }

    /// Stopping and resuming stay one tap away and keep their card.
    @ViewBuilder
    private func pauseButton(_ session: CompanionSessionSnapshot) -> some View {
        if sync.canSteer {
            Button {
                guard selection.sessionID == session.sessionID else { return }
                selection.confirmation = PendingAction(
                    action: session.isPaused ? .resumeSession : .pauseSession, session: session,
                )
            } label: {
                Label(
                    session.isPaused ? "Fortsetzen" : "Aktuellen Schritt anhalten",
                    systemImage: session.isPaused ? "play.fill" : "pause.fill",
                )
                .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.paper)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(Capsule().fill(Theme.surfaceRaised))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("session.pause")
        }
    }

    private func composer(_ session: CompanionSessionSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            KeyboardDoneRow(isFocused: $isComposing)
            if let sendProblem {
                Text(verbatim: sendProblem).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.paper)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("session.composer.problem")
            }
            instructionField(session)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func instructionField(_ session: CompanionSessionSnapshot) -> some View {
        SessionInstructionField(
            session: session, draft: draftBinding(for: session.sessionID),
            picture: pictureBinding(for: session.sessionID), isComposing: $isComposing, isSending: isSending,
        ) { send(to: session) }
    }

    /// What surely did not leave stays in the field; once durably admitted the words move to the
    /// message and its status.
    private func send(to session: CompanionSessionSnapshot) {
        guard selection.sessionID == session.sessionID, !isSending else { return }
        var action = PendingAction(action: .instructSession, session: session, text: selection.draft)
        action.imageData = selection.picture.jpeg
        isSending = true
        sendProblem = nil
        Task {
            let submission = await commands.submit(action)
            isSending = false
            guard let admitted = submission.admittedID else {
                sendProblem = commands.sendError ?? String(localized: "Nicht gesendet, dein Text bleibt stehen.")
                return
            }
            selection.didSend(admitted, action: action)
            isComposing = false
            selection.scrollInstruction = selection.sentInstruction
            selection.sentInstruction = nil
        }
    }

    private func switchSession(to target: UUID) {
        guard target != selection.sessionID else { return }
        isComposing = false
        router.composesInSession = false
        selection.select(target)
    }
}

private extension SessionDetailView {
    func header(_ session: CompanionSessionSnapshot) -> some View {
        HStack(alignment: .top, spacing: 14) {
            let style = session.statusStyle
            Monogram(project: session.group, initial: session.displayName, size: 64)
            VStack(alignment: .leading, spacing: 8) {
                Text(session.displayName).font(.title2.weight(.bold))
                Text(session.lastMessageExcerpt).font(.body).foregroundStyle(.secondary).lineLimit(3)
                HStack(spacing: 6) {
                    Image(systemName: style.symbol).font(.caption.weight(.semibold)).foregroundStyle(style.tint)
                    Text(style.label).font(.caption.weight(.semibold))
                    if let since = session.statusSince {
                        Text("· seit").font(.caption)
                        Text(since, style: .relative).font(.caption)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(style.tint.opacity(0.15)))
                if let goal = session.goalStatusStyle {
                    Label(goal.label, systemImage: goal.symbol)
                        .font(.caption.weight(.semibold)).foregroundStyle(goal.tint)
                }
            }
        }
        .padding(.top, 6)
    }

    /// A picture still being prepared after a switch is dropped instead of joining another session.
    func pictureBinding(for target: UUID) -> Binding<ComposerPictureState> {
        let generation = selection.generation
        return Binding {
            selection.sessionID == target && selection.generation == generation ? selection.picture : .none
        } set: { picture in
            selection.setPicture(picture, for: target, generation: generation)
        }
    }

    /// Delayed keyboard or dictation callbacks keep their original destination's draft.
    func draftBinding(for target: UUID) -> Binding<String> {
        Binding {
            selection.sessionID == target ? selection.draft : selection.drafts[target] ?? ""
        } set: { text in
            if selection.sessionID == target {
                selection.draft = text
            } else {
                selection.drafts[target] = text
            }
        }
    }
}
