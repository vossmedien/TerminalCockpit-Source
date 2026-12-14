import CompanionAPI
import SwiftUI

/// The conversation. Local words stay visible independently of the order in which verdict and mirror
/// arrive; each own message carries its single status.
struct OrchestratorChatMessages: View {
    let lines: [ChatLine]
    var fill = Theme.paper
    var onFill = Theme.onPaper
    var onReply: ((String) -> Void)?
    /// Hands words back to the field of this conversation.
    var takeOver: ((String) -> Void)?
    @Environment(CompanionCommands.self) private var commands
    @Environment(CompanionRouter.self) private var router
    @State private var detailsFor: UUID?

    var body: some View {
        ForEach(lines) { line in
            // Only own messages have a state that moves on its own.
            if outgoing(line) != nil {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    bubble(line, now: context.date)
                }
                .id(line.id)
            } else {
                bubble(line, now: Date()).id(line.id)
            }
        }
        .sheet(item: $detailsFor) { id in
            if let entry = commands.outgoing(commandID: id),
               let result = commands.sync.results[id] ?? entry.verdict, entry.matches(result),
               let receipt = result.receipt {
                NavigationStack {
                    Form { CompanionReceiptDetails(receipt: receipt) }
                        .signalList()
                        .navigationTitle("Annahme und native Wirkung")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Schließen") { detailsFor = nil } }
                        }
                }
                .presentationDetents([.medium, .large])
            }
        }
    }

    @ViewBuilder private func bubble(_ line: ChatLine, now: Date) -> some View {
        switch line {
        case let .mirrored(message):
            let entry = outgoing(line)
            ChatBubble(
                text: OrchestratorView.withoutImageNote(message.bodyText), mine: message.isOwn,
                at: message.createdAt, picture: entry?.thumbnail, status: entry.map { status(of: $0, now: now) },
                fill: fill, onFill: onFill,
                retry: entry.flatMap { entry in commands.canRetry(entry) ? { commands.retryChat(entry.id) } : nil },
                takeOver: entry.flatMap { entry in takeOver.map { take in { take(entry.text) } } },
                showDetails: entry.flatMap(details),
                origin: displayedOrigin(message),
                informationalProvenance: message.informationalProvenance,
                workerReportFileName: message.workerReportFileName,
                workerReportFileDigest: message.workerReportFileDigest,
                workerReportAwaitingAcknowledgement: message.workerReportAwaitingAcknowledgement,
                // A reply says why in its own words; only an own line without a band needs the mark.
                failed: message.failed == true && entry == nil && message.isOwn,
                reply: message.isOwn ? nil : {
                    let quote = OrchestratorView.withoutImageNote(message.bodyText)
                    if let onReply {
                        onReply(quote)
                    } else {
                        router.chatReplyQuote = quote
                    }
                },
            )
        case let .local(entry):
            ChatBubble(
                text: entry.text, mine: true, at: entry.createdAt, picture: entry.thumbnail,
                status: status(of: entry, now: now), fill: fill, onFill: onFill,
                retry: commands.canRetry(entry) ? { commands.retryChat(entry.id) } : nil,
                takeOver: takeOver.map { take in { take(entry.text) } },
                showDetails: details(of: entry),
            )
        }
    }

    private func status(of entry: OutgoingChat, now: Date) -> ChatStatusPresentation {
        ChatStatusPresentation(
            delivery: commands.delivery(of: entry, now: now), canRetry: commands.canRetry(entry, now: now),
            isAwaitingAnswer: commands.isAwaitingAnswer(entry, now: now),
        )
    }

    /// The Mac's receipt is no permanent line any more; it stays one tap below the status.
    private func details(of entry: OutgoingChat) -> (() -> Void)? {
        guard let result = commands.sync.results[entry.plannedCommandID] ?? entry.verdict,
              entry.matches(result), result.receipt != nil else { return nil }
        return { detailsFor = entry.plannedCommandID }
    }

    private func displayedOrigin(_ message: CompanionChatMessage) -> String? {
        guard message.isInformational else { return message.origin }
        return [ChatBubble.agentLabel(message.informationalProvenance), message.origin].compactMap(\.self)
            .joined(separator: " · ")
    }

    private func outgoing(_ line: ChatLine) -> OutgoingChat? {
        commands.outgoing(commandID: line.messageID).flatMap { line.matches($0) ? $0 : nil }
    }
}
