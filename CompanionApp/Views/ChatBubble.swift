import CompanionAPI
import SwiftUI
import UIKit

enum ChatLine: Identifiable {
    enum RowID: Hashable { case mirrored(UUID), local(UUID) }

    case mirrored(CompanionChatMessage)
    case local(OutgoingChat)

    var id: RowID {
        switch self {
        case let .mirrored(message): .mirrored(message.messageID)
        case let .local(entry): .local(entry.plannedCommandID)
        }
    }

    var messageID: UUID {
        switch self {
        case let .mirrored(message): message.messageID
        case let .local(entry): entry.plannedCommandID
        }
    }

    var date: Date {
        switch self {
        case let .mirrored(message): message.createdAt
        case let .local(entry): entry.createdAt
        }
    }

    static func scrollTarget(for commandID: UUID, in lines: [Self]) -> RowID {
        let local = RowID.local(commandID)
        return lines.contains { $0.id == local } ? local : .mirrored(commandID)
    }

    func matches(_ entry: OutgoingChat) -> Bool {
        guard messageID == entry.plannedCommandID else { return false }
        if case let .mirrored(message) = self {
            return entry.matches(message)
        }
        return true
    }
}

/// One chat line; its text can be selected and copied. Long texts start folded; own messages take
/// the recipient's colour and carry the one status there is, right below them.
struct ChatBubble: View {
    let text: String
    let mine: Bool
    let at: Date
    var picture: UIImage?
    var status: ChatStatusPresentation?
    var fill = Theme.paper
    var onFill = Theme.onPaper
    var retry: (() -> Void)?
    var takeOver: (() -> Void)?
    var showDetails: (() -> Void)?
    /// The tile a relayed message came from or is about.
    var origin: String?
    /// Provenance the Mac attached to an informational message.
    var informationalProvenance: String?
    /// Durable worker-report metadata mirrored from the Mac orchestrator.
    var workerReportFileName: String?
    var workerReportFileDigest: String?
    var workerReportAwaitingAcknowledgement: Bool?
    var failed = false
    /// Answers exactly this message: the composer quotes it.
    var reply: (() -> Void)?
    @State private var expanded = false

    var body: some View {
        let long = text.count > 280
        HStack {
            if mine {
                Spacer(minLength: 40)
            }
            VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
                VStack(alignment: .leading, spacing: 6) {
                    if let origin {
                        Label("@ \(origin)", systemImage: "rectangle.on.rectangle")
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if let picture {
                        Image(uiImage: picture).resizable().scaledToFit()
                            .frame(maxWidth: 220, maxHeight: 260)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .accessibilityLabel("Gesendetes Bild")
                    }
                    if !text.isEmpty {
                        SelectableText(
                            text: text, style: .body, lineLimit: long && !expanded ? 5 : nil, color: UIColor(textColor),
                        )
                    }
                    // The orchestrator's chat names the speaker above the text already.
                    if informationalProvenance != nil, origin == nil {
                        Label(
                            Self.agentLabel(informationalProvenance),
                            systemImage: "person.crop.circle.badge.checkmark",
                        )
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    if workerReportFileName != nil || workerReportFileDigest != nil {
                        workerReportMetadata
                    }
                    if long {
                        Button(
                            expanded ? "Weniger" : "Mehr", systemImage: expanded ? "chevron.up" : "chevron.down",
                        ) { withAnimation(.snappy) { expanded.toggle() } }
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 32, minHeight: 32)
                            .font(.caption.weight(.semibold)).foregroundStyle(textColor)
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 15).padding(.vertical, 12)
                .foregroundStyle(textColor)
                .background { bubbleShape }
                if let status {
                    DeliveryLabel(status: status, retry: retry, takeOver: takeOver, showDetails: showDetails)
                }
                HStack(spacing: 6) {
                    Text(at, style: .time)
                    // The Mac marks a failed delivery, an orchestrator that could not answer and a request
                    // left open when the Cockpit quit alike; the text says which.
                    if failed {
                        Label("Nicht beantwortet", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Theme.paper)
                    }
                    if let reply {
                        Button("Antworten", systemImage: "arrowshape.turn.up.left", action: reply)
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                            .font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondary)
                            .buttonStyle(.borderless)
                    }
                }
                .font(.caption2).foregroundStyle(.secondary)
                .padding(.horizontal, 6)
            }
            if !mine {
                Spacer(minLength: 40)
            }
        }
    }

    private var isUnsent: Bool {
        status?.isFailed == true
    }

    private var textColor: Color {
        !mine || isUnsent ? Theme.paper : onFill
    }

    /// Words that did not arrive stay readable but no longer look like a sent message.
    @ViewBuilder private var bubbleShape: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        if isUnsent, mine {
            shape.strokeBorder(Theme.secondary, style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
        } else {
            shape.fill(mine ? fill : Theme.surface)
        }
    }

    /// Who speaks in a message that is none of the user's own words.
    static func agentLabel(_ provenance: String?) -> String {
        provenance == CompanionChatMessage.operatorTaskProvenance
            ? String(localized: "Auftrag eines Agenten") : String(localized: "Agenteninformation")
    }

    @ViewBuilder private var workerReportMetadata: some View {
        Divider()
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "doc.text")
            if let workerReportFileName {
                Text(workerReportFileName).lineLimit(1)
            }
            if let workerReportFileDigest {
                Text(shortDigest(workerReportFileDigest)).monospaced().lineLimit(1)
            }
            if workerReportAwaitingAcknowledgement == true {
                Text("Bestätigung ausstehend").foregroundStyle(Theme.paper)
            }
        }
        .font(.caption2).foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    private func shortDigest(_ digest: String) -> String {
        guard digest.count > 12 else { return digest }
        return "\(digest.prefix(6))…\(digest.suffix(4))"
    }
}
