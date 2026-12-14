import CompanionAPI
import SwiftUI
import UIKit

/// „Erfassen“ (board plan §10.2): the user's words go once as `captureTask` through the existing
/// command path; the Mac's intake files them as an issue in the intake repository and answers with
/// the issue number. A duplicate becomes a comment on the existing issue. The project choice stays
/// on the Mac (`captureRepository` nil = automatic): the phone knows no repository names.
struct BoardCaptureForm: View {
    @Binding var draft: String
    @Binding var busy: Bool
    let fill: Color
    let foreground: Color
    @Environment(CompanionCommands.self) private var commands
    @Environment(\.dismiss) private var dismiss
    @State private var submittedID: UUID?
    @State private var dictation = DictationFinish()
    @FocusState private var isWriting: Bool

    private var delivery: TrackedDelivery? {
        submittedID.flatMap { id in commands.deliveries.last { $0.id == id } }
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !busy && submittedID == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Aufgabe erfassen").font(.signal(.subheadline, .heavy))
                Text("Ins Board").font(.signal(.title)).lineLimit(1).minimumScaleFactor(0.5)
            }
            .accessibilityElement(children: .combine)
            ZStack(alignment: .topLeading) {
                if draft.isEmpty {
                    Text("Was ist kaputt oder fehlt?").font(.title3.weight(.medium)).opacity(0.62)
                        .padding(.top, 8).padding(.leading, 5).accessibilityHidden(true)
                }
                TextEditor(text: $draft)
                    .font(.title3.weight(.medium)).scrollContentBackground(.hidden)
                    .focused($isWriting)
                    .disabled(busy || submittedID != nil)
                    .accessibilityLabel("Aufgabe für das Board")
                    .accessibilityIdentifier("capture.editor")
            }
            Text("Projekt: automatisch über den Eingang. Ist die Aufgabe schon bekannt, wird sie dort ergänzt.")
                .font(.footnote.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            notices
            HStack(spacing: 8) {
                DictationButton(text: $draft, foreground: foreground, finish: dictation)
                Spacer(minLength: 0)
                if submittedID == nil {
                    sendButton
                } else {
                    Button("Schließen") { dismiss() }.font(.body.weight(.semibold)).frame(minHeight: 44)
                        .disabled(busy)
                }
            }
        }
        .onAppear { isWriting = true }
    }

    private var sendButton: some View {
        Button { Task { await send() } } label: {
            HStack(spacing: 8) {
                Text("Erfassen").font(.signal(.body, .heavy))
                Image(systemName: "tray.and.arrow.down").font(.subheadline.weight(.heavy))
            }
            .foregroundStyle(fill).padding(.horizontal, 20).frame(minHeight: 48)
            .background(Capsule().fill(foreground))
        }
        .buttonStyle(.plain).disabled(!canSend).opacity(canSend ? 1 : 0.45)
        .accessibilityLabel("Aufgabe ins Board erfassen")
        .accessibilityIdentifier("capture.send")
    }

    @ViewBuilder private var notices: some View {
        if let delivery {
            VStack(alignment: .leading, spacing: 6) {
                SessionDeliveryStatus(state: commands.state(of: delivery))
                if let detail = delivery.verdict?.detail {
                    Text(detail).font(.callout).foregroundStyle(Theme.paper).textSelection(.enabled)
                }
                if commands.canRetry(delivery) {
                    Button("Erneut senden") { Task { await commands.retryDelivery(delivery.id) } }
                }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        if let error = commands.sendError ?? commands.deliveryStorageError {
            Text(error).font(.callout.weight(.semibold))
        }
    }

    private func send() async {
        guard canSend else { return }
        busy = true
        isWriting = false
        defer { busy = false }
        await dictation()
        let words = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        let command = CompanionCommand(action: .captureTask, text: words, deviceName: UIDevice.current.name)
        submittedID = command.commandID
        _ = await commands.send(command, label: CompanionCommand.Action.captureTask.deliveryLabel(target: nil))
        if commands.deliveries.contains(where: { $0.id == command.commandID }) {
            draft = ""
        } else {
            submittedID = nil
        }
    }
}
