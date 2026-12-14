import SwiftUI

/// A local echo is always labeled with its actual delivery state, never as an agent reply.
struct SessionOutgoingMessage: View {
    let delivery: TrackedDelivery
    @Environment(CompanionCommands.self) private var commands

    var body: some View {
        HStack {
            Spacer(minLength: 36)
            VStack(alignment: .trailing, spacing: 6) {
                Text("Du · \(delivery.command.createdAt.formatted(date: .omitted, time: .shortened))")
                    .font(.caption2).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 10) {
                    if let text = delivery.sessionMessageText {
                        SelectableText(text: text, lineLimit: nil)
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        SessionDeliveryStatus(state: commands.state(of: delivery, now: context.date))
                    }
                    if commands.canRetry(delivery) {
                        Button("Erneut senden", systemImage: "arrow.clockwise") {
                            Task { await commands.retryDelivery(delivery.id) }
                        }
                        .labelStyle(.iconOnly).buttonStyle(.bordered)
                        .accessibilityIdentifier("session.delivery.retry.\(delivery.id)")
                    }
                }
                .surfaceCard(tint: Theme.action, radius: 18)
            }
        }
        // Without a container of its own this identifier would replace those of the rows inside.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.outgoing.\(delivery.id)")
    }
}

struct SessionDeliveryStatus: View {
    let state: DeliveryState

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.caption).foregroundStyle(tint)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("session.delivery.status")
    }

    private var text: String {
        switch state {
        case .sending: String(localized: "Wird gesendet …")
        case .sent: String(localized: "In iCloud · wartet auf den Mac")
        case .waitingForInput: String(localized: "Am Mac angekommen · wartet auf freie Eingabe")
        case .delivered: String(localized: "Zugestellt")
        case let .alreadyHandled(reason): reason
        case let .unclear(reason): String(localized: "Zustellung unklar: \(reason)")
        case let .failed(reason, _): reason
        }
    }

    private var symbol: String {
        switch state {
        case .sending: "arrow.up.circle"
        case .sent: "icloud"
        case .waitingForInput: "hourglass"
        case .delivered, .alreadyHandled: "checkmark.circle"
        case .unclear: "questionmark.circle"
        case .failed: "exclamationmark.circle"
        }
    }

    private var tint: Color {
        switch state {
        case .delivered: Theme.doneText
        case .failed, .unclear: Theme.paper
        default: .secondary
        }
    }
}
