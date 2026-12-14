import CoreDomain
import DesignSystem
import SwiftUI

/// Something the Cockpit did on its own (a worker started, a result arrived), as a quiet line.
struct OrchestrationEventRow: View {
    let event: OrchestrationChatMessage

    private var isYolo: Bool {
        event.text.contains("(YOLO)")
    }

    private var isJev: Bool {
        event.text.contains(CockpitJev.timelineMarker) && !isYolo
    }

    private var symbol: String {
        isFinish ? SessionStatus.done.symbol : isYolo ? "checkmark.seal.fill" : isJev ? "scalemass" : "gearshape.2"
    }

    private var tint: Color {
        isFinish ? SessionStatus.done.color : isYolo ? .orange : isJev ? .purple : .secondary
    }

    private var isFinish: Bool {
        event.text.hasPrefix("**Fertig**")
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(isJev ? "Jev" : String(localized: "Cockpit", bundle: .main))
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                CockpitMarkdownText(event.text).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(4).textSelection(.enabled)
            }
            Spacer(minLength: 6)
            Text(event.createdAt.formatted(date: .omitted, time: .shortened))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
