import BoardFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// Text, project (default automatic = intake repository) and the duplicate note. The words go into the
/// issue as typed; macOS dictation works in the field. Sending uses the same path as the iPhone command.
struct CockpitCaptureSheet: View {
    let close: () -> Void
    @State private var text = ""
    @State private var repository: String?
    @State private var busy = false
    @State private var result: CockpitBoardIntakeResult?
    @FocusState private var isWriting: Bool
    private let intake = CockpitBoardIntake.shared

    private var canSend: Bool {
        !busy && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.large) {
            Text(String(localized: "Neue Aufgabe erfassen", bundle: .main))
                .font(.cockpitSignal(.title2))
                .accessibilityAddTraits(.isHeader)
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 140, maxHeight: .infinity)
                .cockpitSignalTextField()
                .focused($isWriting)
                .disabled(busy)
                .accessibilityLabel(String(localized: "Aufgabentext", bundle: .main))
            Picker(String(localized: "Projekt", bundle: .main), selection: $repository) {
                Text(String(localized: "Automatisch (Eingang)", bundle: .main)).tag(String?.none)
                ForEach(intake.projectRepositories, id: \.self) { Text(verbatim: $0).tag(String?.some($0)) }
            }
            .disabled(busy)
            Text(String(
                // swiftlint:disable:next line_length
                localized: "Gibt es schon ein Anliegen mit gleichem Inhalt, wird dein Text dort als Kommentar ergänzt statt ein neues Issue anzulegen.",
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(CockpitSignal.secondary)
            if let result {
                Label(CockpitBoardIntakeTexts.message(for: result), systemImage: icon(result))
                    .font(.callout).foregroundStyle(color(result))
                    .accessibilityLabel(CockpitBoardIntakeTexts.message(for: result))
            }
            HStack(spacing: CockpitSpacing.small) {
                Spacer()
                Button(String(localized: "Schließen", bundle: .main), action: close)
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                Button(String(localized: "Erfassen", bundle: .main)) { Task { await send() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(CockpitSignalActionButtonStyle())
                    .disabled(!canSend)
            }
        }
        .padding(20)
        .cockpitResizableSheet(minWidth: 420, idealWidth: 540, minHeight: 320, idealHeight: 400)
        .task {
            await intake.prepare()
            isWriting = true
        }
    }

    private func send() async {
        busy = true
        defer { busy = false }
        let outcome = await intake.capture(text: text, repository: repository, source: .cockpit)
        result = outcome
        switch outcome {
        case .created, .commented, .reopened, .createdNotOnBoard: text = ""
        default: break
        }
    }

    private func icon(_ result: CockpitBoardIntakeResult) -> String {
        switch result {
        case .created, .commented, .reopened: "checkmark.circle.fill"
        default: "exclamationmark.triangle.fill"
        }
    }

    private func color(_ result: CockpitBoardIntakeResult) -> Color {
        switch result {
        case .created, .commented, .reopened: CockpitSignal.Role.done.text
        default: CockpitSignal.Role.error.text
        }
    }
}
