import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

/// Reply to one entry, either to its session or to the orchestrator. The reply shows up in the
/// thread right below the entry.
struct OrchestrationThreadReply: View {
    let thread: OrchestrationFeedThread
    let projectName: String
    let controller: OrchestrationController
    let close: () -> Void
    @State private var destination = OrchestrationReplyDestination.session
    @State private var text = ""
    @State private var isSending = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            HStack(spacing: CockpitSpacing.small) {
                Picker(String(localized: "Antwort an", bundle: .main), selection: $destination) {
                    Text(String(localized: "an \(projectName)", bundle: .main))
                        .tag(OrchestrationReplyDestination.session)
                    Text(String(localized: "an Orchestrator", bundle: .main))
                        .tag(OrchestrationReplyDestination.orchestrator)
                }
                .pickerStyle(.segmented).fixedSize()
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main), action: close)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle()).keyboardShortcut(.cancelAction)
            }
            if destination == .session, !canReachSession {
                Text(String(localized: "Im Modus Beobachten geht die Antwort nur an den Orchestrator.", bundle: .main))
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            CockpitReplyComposer(
                placeholder: destination == .session
                    ? String(localized: "Antwort an \(projectName) …", bundle: .main)
                    : String(localized: "Frage an den Orchestrator zu diesem Eintrag …", bundle: .main),
                text: $text, tint: CockpitSignal.action, isSending: isSending, send: send,
            )
            .disabled(destination == .session && !canReachSession)
        }
        .onAppear { destination = canReachSession ? .session : .orchestrator }
    }

    private var canReachSession: Bool {
        controller.state.settings.mode != .observe
    }

    private func send() {
        guard !isSending, text.nonEmptyTrimmed != nil else { return }
        isSending = true
        let message = text
        Task {
            await OrchestrationThreadReply.deliver(
                message, to: destination, thread: thread, projectName: projectName, controller: controller,
            )
            isSending = false
            text = ""
            close()
        }
    }

    /// Sends a reply to the chosen destination, tied to the thread's entry.
    static func deliver(
        _ text: String, to destination: OrchestrationReplyDestination, thread: OrchestrationFeedThread,
        projectName: String, controller: OrchestrationController,
    ) async {
        switch destination {
        case .session:
            await controller.instruct(taskID: thread.taskID, text: text, replyTo: thread.root.actionID)
        case .orchestrator:
            let quoted = OrchestrationChatMessage.replyText(text, about: thread.root, projectName: projectName)
            await controller.sendChat(quoted, inReplyTo: thread.root.actionID, userQuestion: true)
        }
    }
}

/// A chat message about an entry, inside its thread.
struct OrchestrationThreadChatRow: View {
    let message: OrchestrationChatMessage
    var perform: ((CockpitMarkdownAction) -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            OrchestrationChatAvatar(role: message.role)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(message.role == .user
                        ? String(localized: "Du an Orchestrator", bundle: .main)
                        : String(localized: "Orchestrator", bundle: .main))
                        .font(.callout.weight(.semibold))
                    Spacer(minLength: 6)
                    Text(message.createdAt.formatted(date: .omitted, time: .shortened))
                        .font(.caption.monospacedDigit()).foregroundStyle(CockpitSignal.secondary)
                }
                CockpitMarkdownView(message.ownText, perform: perform).font(.callout)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// The thread's state in words and a symbol: open, waiting since when, done, or silent.
struct OrchestrationThreadStatusBadge: View {
    let status: OrchestrationThreadStatus
    let projectName: String
    var now = Date()

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.medium)).foregroundStyle(tint).lineLimit(1)
            .accessibilityLabel(title)
    }

    private var title: String {
        switch status {
        case .needsDecision: String(localized: "Vorschlag · wartet auf dich", bundle: .main)
        case let .awaitingAnswer(since): String(
                localized: "Zugestellt · wartet seit \(minutes(since)) Min.", bundle: .main,
            )
        case let .noAnswer(since): String(
                localized: "Keine Antwort seit \(since.formatted(date: .omitted, time: .shortened))", bundle: .main,
            )
        case .orchestratorAnswering: String(localized: "Orchestrator antwortet …", bundle: .main)
        case .done: String(localized: "Erledigt", bundle: .main)
        case .dismissed: String(localized: "Verworfen", bundle: .main)
        case .superseded: String(localized: "Abgelöst", bundle: .main)
        case .failed: String(localized: "Zustellung fehlgeschlagen", bundle: .main)
        case .informational: String(localized: "Beobachtung", bundle: .main)
        }
    }

    private var symbol: String {
        switch status {
        case .needsDecision: "hand.raised"
        case .awaitingAnswer, .orchestratorAnswering: "clock"
        case .noAnswer: "clock.badge.exclamationmark"
        case .done: "checkmark.circle.fill"
        case .dismissed: "xmark.circle"
        case .superseded: "arrow.triangle.2.circlepath"
        case .failed: "exclamationmark.triangle.fill"
        case .informational: "eye"
        }
    }

    private var tint: Color {
        switch status {
        case .done: CockpitSignal.doneText
        case .needsDecision, .noAnswer, .failed: CockpitSignal.actionText
        default: CockpitSignal.secondary
        }
    }

    private func minutes(_ since: Date) -> Int {
        max(1, Int(now.timeIntervalSince(since) / 60))
    }
}
