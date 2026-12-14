import SwiftUI

struct SpikeContentView: View {
    @ObservedObject var model: SpikeViewModel

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            TerminalSurfaceView(session: model.session)
                .background(Color(nsColor: .textBackgroundColor))
        }
        .frame(minWidth: 880, minHeight: 560)
        .task {
            await model.runOptInE2E()
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Button("Ordner wählen", systemImage: "folder") {
                model.chooseWorkingDirectory()
            }
            .disabled(!model.canChooseWorkingDirectory)
            Text(model.workingDirectory.path(percentEncoded: false))
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()
            Label(model.status, systemImage: model.isRunning ? "circle.fill" : "terminal")
                .foregroundStyle(model.isRunning ? .green : .secondary)
                .accessibilityLabel("Terminalstatus: \(model.status)")

            if model.isRunning {
                Button("Beenden", systemImage: "stop.fill") {
                    model.terminate()
                }
            } else {
                Button("Codex starten", systemImage: "play.fill") {
                    model.startCodex()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canStart)
            }
        }
        .padding(12)
    }
}
