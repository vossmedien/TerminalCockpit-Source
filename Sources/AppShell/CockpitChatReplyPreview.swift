import CoreDomain
import DesignSystem
import SwiftUI

struct CockpitChatReplyPreview {
    let title: String
    let text: String
    let cancel: () -> Void
}

struct CockpitChatReplyStrip: View {
    let reply: CockpitChatReplyPreview

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "arrowshape.turn.up.left").foregroundStyle(CockpitSignal.info)
            VStack(alignment: .leading, spacing: 3) {
                Text(reply.title).font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.paper)
                Text(reply.text).font(.caption).foregroundStyle(CockpitSignal.secondary).lineLimit(2)
            }
            Spacer(minLength: 4)
            Button("Antwortbezug entfernen", systemImage: "xmark", action: reply.cancel)
                .labelStyle(.iconOnly).buttonStyle(CockpitIconButtonStyle())
                .help(String(localized: "Antwortbezug entfernen", bundle: .main))
                .accessibilityIdentifier("chat.reply.cancel")
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(
            CockpitSignal.surfaceRaised,
            in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
        )
        .overlay(alignment: .leading) { Capsule().fill(CockpitSignal.info).frame(width: 3).padding(.vertical, 6) }
        .accessibilityIdentifier("chat.reply.context")
    }
}

extension OrchestrationChatQuote {
    var displayAuthor: String {
        if isEvent {
            return "Cockpit"
        }
        if let source {
            return source
        }
        if provenance == .externalAgentInformation {
            return role == .user ? "Agentenmeldung" : "Orchestrator · intern"
        }
        return role == .user ? "Du" : "Orchestrator"
    }
}
