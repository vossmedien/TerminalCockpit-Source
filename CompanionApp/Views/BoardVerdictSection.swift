import CompanionAPI
import SwiftUI

/// "Bitte prüfen" on the iPhone: "Passt" or "Noch kaputt" with words, sent as `boardVerdict` (board
/// plan §7.3). A tap sends the verdict once: the command ID follows the waiting occurrence and the
/// words, so a repeated tap is the same command. "Noch kaputt" needs words, as on the Mac.
struct BoardVerdictSection: View {
    let question: CompanionQuestion
    let isSending: Bool
    /// Returns whether the command was written; the sheet closes before it is awaited.
    let send: (_ fits: Bool, _ note: String?) async -> Bool
    @State private var note = ""
    @State private var tapped = false

    private var trimmed: String {
        note.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Section {
            Button("Passt", systemImage: "checkmark") { submit(fits: true) }
                .accessibilityIdentifier("board.verdict.fits")
        }
        Section("Noch kaputt") {
            TextField("Was ist noch kaputt?", text: $note, axis: .vertical)
                .lineLimit(2 ... 6)
                .accessibilityIdentifier("board.verdict.note")
            Button("Noch kaputt senden", systemImage: "xmark", role: .destructive) { submit(fits: false) }
                .disabled(trimmed.isEmpty)
                .accessibilityIdentifier("board.verdict.broken")
        }
        .disabled(tapped || isSending)
    }

    private func submit(fits: Bool) {
        guard !tapped, !isSending else { return }
        tapped = true
        Task { _ = await send(fits, fits ? nil : trimmed) }
    }
}
