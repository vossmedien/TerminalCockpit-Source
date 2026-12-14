import CompanionAPI
import SwiftUI

/// One reply of the session, whole: long ones start folded and open with "Mehr", nothing is cut.
struct TimelineMessage: View {
    let text: String
    var reply: (() -> Void)?
    var fileLinks: [CompanionFileReference] = []
    @State private var expanded = false

    var body: some View {
        let long = text.count > 700
        VStack(alignment: .leading, spacing: 6) {
            SelectableText(text: text, lineLimit: long && !expanded ? 10 : nil)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 16) {
                if long {
                    Button(expanded ? "Weniger" : "Ganzen Text zeigen") {
                        withAnimation(.snappy) { expanded.toggle() }
                    }
                }
                if let reply {
                    Button("Antworten", systemImage: "arrowshape.turn.up.left", action: reply)
                }
            }
            .font(.caption.weight(.semibold)).foregroundStyle(Theme.actionText)
            .buttonStyle(.plain)
        }
        .surfaceCard(radius: 14)
        .companionFileLinks(fileLinks)
    }
}
