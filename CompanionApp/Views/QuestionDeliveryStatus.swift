import CompanionAPI
import SwiftUI

/// The answer's way on the card itself: on its way, waiting on the Mac, or failed with the reason
/// and a retry, instead of a card that silently came back.
struct QuestionDeliveryStatus: View {
    let delivery: TrackedDelivery
    let state: DeliveryState
    @Environment(CompanionCommands.self) private var commands

    var body: some View {
        switch state {
        case .sending, .sent:
            Label("Deine Antwort ist unterwegs zum Mac …", systemImage: "paperplane")
                .font(.footnote.weight(.medium))
        case .waitingForInput:
            Label("Angekommen · wird getippt, sobald die Eingabe der Session frei ist", systemImage: "hourglass")
                .font(.footnote.weight(.medium))
        case .delivered:
            Label("Zugestellt", systemImage: "checkmark.circle.fill").font(.footnote.weight(.medium))
                .foregroundStyle(Theme.doneText)
        case let .alreadyHandled(reason):
            Label(reason, systemImage: "checkmark.circle").font(.footnote.weight(.medium))
        case let .unclear(reason):
            Label("Unklar, bitte am Mac prüfen · \(reason)", systemImage: "questionmark.circle")
                .font(.footnote.weight(.medium))
        case let .failed(reason, _):
            VStack(alignment: .leading, spacing: 8) {
                Label("Nicht zugestellt · \(reason)", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                if let text = delivery.command.text, delivery.command.action == .answerQuestion {
                    Text("„\(text)“").font(.footnote).foregroundStyle(Theme.secondary).lineLimit(2)
                }
                if commands.canRetry(delivery) {
                    Button("Erneut senden", systemImage: "arrow.clockwise") {
                        Task { await commands.retryDelivery(delivery.id) }
                    }
                    .font(.footnote.weight(.bold)).foregroundStyle(Theme.onColor)
                    .padding(.horizontal, 14).frame(minHeight: 44)
                    .background(Capsule().fill(Theme.action))
                    .buttonStyle(.plain)
                }
            }
        }
    }
}
