import CompanionAPI
import SwiftUI
import UIKit

/// Something the user is about to ask the Mac to do; shown on a confirmation card first.
struct PendingAction: Identifiable {
    let id = UUID()
    let createdAt = Date()
    let action: CompanionCommand.Action
    var sessionID: UUID?
    var sessionTitle: String?
    var sourceAccountID: UUID?
    var sourceThreadID: String?
    var targetBinding: CompanionSessionBinding?
    var questionID: String?
    var text: String?
    /// A downscaled JPEG for an instruction; the Mac stores it and passes its path on.
    var imageData: Data?
    /// The page a typed answer belongs to.
    var pageKey: String?
    /// What the card shows when `text` is an option's wire form, not words.
    var displayText: String?

    init(
        action: CompanionCommand.Action,
        session: CompanionSessionSnapshot? = nil,
        questionID: String? = nil,
        text: String? = nil,
    ) {
        let binding = action.bindingAction != nil || action.requiresBinding ? session?.binding : nil
        self.action = binding == nil ? action : action.bindingAction ?? action
        sessionID = session?.sessionID
        sessionTitle = session.map { "\($0.project) · \($0.title)" }
        sourceAccountID = session?.sourceAccountID
        sourceThreadID = session?.sourceThreadID
        targetBinding = binding
        self.questionID = questionID
        self.text = text
    }

    var title: String {
        switch action {
        case .instructSession, .instructBoundSession: String(localized: "Anweisung senden?")
        case .pauseSession, .pauseBoundSession: String(localized: "Aktuellen Schritt anhalten?")
        case .resumeSession, .resumeBoundSession: String(localized: "Session fortsetzen?")
        case .approveDelegation: String(localized: "Delegation freigeben?")
        case .declineDelegation: String(localized: "Delegation ablehnen?")
        case .pauseOrchestration: String(localized: "Orchestrierung pausieren?")
        case .resumeOrchestration: String(localized: "Orchestrierung fortsetzen?")
        case .setOrchestrationMode: String(localized: "Betriebsart ändern?")
        case .answerQuestion: String(localized: "Antwort senden?")
        case .chat: String(localized: "Nachricht senden?")
        case .startSession: String(localized: "Neue Session starten?")
        case .projectChat: String(localized: "Nachricht an den Projektkoordinator senden?")
        case .chooseOption: String(localized: "Option wählen?")
        case .summarizeSession: String(localized: "Letzte Arbeiten zusammenfassen?")
        case .cancelSessionSummary: String(localized: "Zusammenfassung abbrechen?")
        case .updateInboxDisposition: String(localized: "Mitteilung ändern?")
        case .changeSessionModel: String(localized: "Modell ändern?")
        case .repairSession: String(localized: "Verbindung reparieren?")
        case .manageSchedule: String(localized: "Zeitplan ändern?")
        case .readSessionFile: String(localized: "Datei öffnen?")
        case .archiveWorkflowTask: String(localized: "Arbeitsauftrag archivieren?")
        case .captureTask: String(localized: "Aufgabe erfassen?")
        case .boardVerdict: String(localized: "Urteil senden?")
        }
    }

    func command(deviceName: String) -> CompanionCommand {
        var command = CompanionCommand(
            commandID: id, action: action, questionID: questionID, sessionID: sessionID,
            text: text, imageData: imageData, deviceName: deviceName, createdAt: createdAt,
        )
        command.sourceAccountID = sourceAccountID
        command.sourceThreadID = sourceThreadID
        command.targetBinding = targetBinding
        command.pageKey = pageKey
        return command
    }
}

/// What became of a submitted action; `admittedID` means the draft may go.
struct PendingSubmission {
    var sentID: UUID?
    var admittedID: UUID?
}

extension CompanionCommands {
    func submit(_ action: PendingAction) async -> PendingSubmission {
        let original = action.command(deviceName: UIDevice.current.name)
        let outcome = await sendOutcome(original, label: action.action.deliveryLabel(target: action.sessionTitle))
        var submission = PendingSubmission()
        if case let .sent(id) = outcome {
            submission.sentID = id
        }
        // What surely did not leave stays for "Senden" again: the receipt keeps no picture, and a
        // bound instruction offers no retry later.
        if case .knownUnsent = outcome,
           original.imageData != nil || deliveries.first(where: { $0.id == original.commandID }).map(canRetry) != true {
            return submission
        }
        if deliveries.contains(where: { $0.command == original.withoutImage() }) {
            // Durable admission clears the draft even when upload is uncertain; its original receipt remains.
            submission.admittedID = original.commandID
        }
        return submission
    }
}

/// What must not go out on one tap: a stop, a permission, a change of mode. Target and exact words,
/// then an explicit "Senden". A normal message needs no card (ADR 0056).
struct ConfirmationCard: View {
    let action: PendingAction
    var onSent: (UUID) -> Void = { _ in }
    @Environment(CompanionCommands.self) private var commands
    @Environment(\.dismiss) private var dismiss
    @State private var sentID: UUID?
    @State private var isSending = false
    @State private var wasRefused = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(action.title).font(.title3.weight(.semibold))
                if let target = action.sessionTitle {
                    LabeledContent("Ziel-Session", value: target)
                }
                if action.imageData != nil {
                    Label("Bild wird mitgesendet", systemImage: "photo").font(.footnote).foregroundStyle(.secondary)
                }
                if let text = action.displayText ?? action.text, !text.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Text").font(.caption).foregroundStyle(.secondary)
                        Text(text)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                if isSending {
                    SendingLine()
                } else if let sentID {
                    CommandOutcomeLine(result: commands.result(for: sentID), isPending: true)
                } else if wasRefused {
                    Text(commands.sendError ?? String(localized: "Nicht gesendet, bitte erneut versuchen."))
                        .font(.footnote.weight(.semibold))
                }
                HStack {
                    Button(sentID == nil ? "Abbrechen" : "Schließen") { dismiss() }
                        .buttonStyle(.bordered)
                    Spacer()
                    if sentID == nil {
                        Button("Senden", action: send)
                            .accessibilityIdentifier("command.confirm." + action.id.uuidString)
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.actionText)
                            .disabled(isSending)
                    }
                }
                Label("Das führt der Mac erst nach deiner Bestätigung aus.", systemImage: "checkmark.shield")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(24)
        }
    }

    private func send() {
        isSending = true
        Task {
            let submission = await commands.submit(action)
            sentID = submission.sentID
            isSending = false
            wasRefused = submission.admittedID == nil
            if let admitted = submission.admittedID {
                onSent(admitted)
                dismiss()
            }
        }
    }
}
