import CompanionAPI
import SwiftUI

struct SessionTimelineView: View {
    let session: CompanionSessionSnapshot
    let reply: (String) -> Void
    @Environment(CompanionCommands.self) private var commands

    var body: some View {
        let entries = SessionTimelineEntry.merged(
            messages: session.messages, outgoing: commands.sessionInstructions(session.sessionID),
        )
        VStack(alignment: .leading, spacing: 12) {
            Text("Zuletzt").font(.headline)
            if entries.isEmpty {
                Text("Noch keine Nachrichten gespiegelt.").font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(entries) { entry in
                Group {
                    switch entry {
                    case let .outgoing(delivery):
                        SessionOutgoingMessage(delivery: delivery)
                    case let .agent(message):
                        HStack(alignment: .top, spacing: 12) {
                            Circle().fill(Theme.done).frame(width: 9, height: 9).padding(.top, 5)
                                .shadow(color: Theme.done, radius: 4)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 4) {
                                    if message.isObservedTime == true {
                                        Text("Gesehen")
                                    }
                                    Text(message.at, format: .dateTime.hour().minute())
                                    Text("· " + session.provider)
                                }.font(.caption2).foregroundStyle(.secondary)
                                TimelineMessage(
                                    text: message.text, reply: { reply(message.text) },
                                    fileLinks: session
                                        .fileLinks(forMessageID: "reply:" + CompanionFileReference
                                            .messageKey(message.stableKey)),
                                )
                            }
                        }
                    }
                }
                .id(entry.id)
            }
        }
    }
}
