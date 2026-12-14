import CompanionAPI
import SwiftUI

/// What became of the user's answers and instructions, floating over the top of every tab without
/// moving it: sending, on the Mac, waiting for a free input, delivered, or failed with the reason
/// and "Wiederholen". One compact stack with a counter; the row that needs the user (failed,
/// unclear) leads. Delivered rows fade on their own, a failed one stays until retried, swiped away
/// or closed, so nothing is lost without a word.
struct DeliveryBanner: View {
    @Environment(CompanionCommands.self) private var commands
    @Environment(CompanionSync.self) private var sync
    @Environment(CompanionRouter.self) private var router
    @State private var expanded = false

    /// A message in the open session shows its state at the message, not a second time up here.
    private func shown(now: Date = Date()) -> [TrackedDelivery] {
        commands.visibleDeliveries(now: now).filter { delivery in
            delivery.command.action.sessionAction != .instructSession
                || delivery.command.sessionID != router.openedSessionID
        }
    }

    var body: some View {
        Group {
            // The clock runs only while something is shown; it fades delivered rows out.
            if storageError != nil || !shown().isEmpty {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    stack(now: context.date)
                }
                .padding(.horizontal, 12)
            }
        }
        .task { await commands.settleDeliveries() }
        // One haptic per verdict that arrives, none when rows are tidied away.
        .sensoryFeedback(trigger: commands.verdictEvent) { _, event in
            event.map { $0.delivered ? .success : .error }
        }
    }

    private func stack(now: Date) -> some View {
        let ordered = Self.ordered(shown(now: now)) { commands.displayState(of: $0, now: now) }
        let shown = expanded ? Array(ordered.prefix(3)) : Array(ordered.prefix(1))
        return VStack(spacing: 6) {
            if let error = storageError {
                storageFailure(error, revision: commands.deliveryStorageFailureRevision)
            }
            ForEach(shown) { delivery in
                DeliveryRow(
                    delivery: delivery, state: commands.displayState(of: delivery, now: now),
                    progress: commands.progress(of: delivery, now: now),
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            if ordered.count > 1 {
                Button(
                    expanded ? String(localized: "Weniger zeigen") : String(localized: "+\(ordered.count - 1) weitere"),
                ) {
                    withAnimation(.snappy) { expanded.toggle() }
                }
                .font(.caption.weight(.semibold)).buttonStyle(.plain).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
                .accessibilityIdentifier("delivery.more")
            }
        }
        // A stacked edge hints at the rows behind the leading one.
        .background(alignment: .bottom) {
            if !expanded, ordered.count > 1 {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.regularMaterial)
                    .padding(.horizontal, 10).frame(height: 20).offset(y: -18).opacity(0.7)
            }
        }
        .animation(.snappy, value: shown.map(\.id))
        .onChange(of: ordered.count) { _, count in
            if count < 2 {
                expanded = false
            }
        }
    }

    /// What needs the user first (failed, unclear), then the newest; ties keep their order.
    static func ordered(_ deliveries: [TrackedDelivery], state: (TrackedDelivery) -> DeliveryState)
        -> [TrackedDelivery] {
        deliveries.enumerated().sorted { lhs, rhs in
            let left = state(lhs.element), right = state(rhs.element)
            let lhsAttention = left.isFailure || left.isUnclear, rhsAttention = right.isFailure || right.isUnclear
            return lhsAttention != rhsAttention ? lhsAttention : lhs.offset > rhs.offset
        }.map(\.element)
    }

    private var storageError: String? {
        guard commands.acknowledgedDeliveryStorageFailureRevision != commands.deliveryStorageFailureRevision
        else { return nil }
        return commands.deliveryStorageError
    }

    private func storageFailure(_ error: String, revision: UInt64) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.paper)
                .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text("Lokaler Speicherfehler").font(.footnote.weight(.semibold)).lineLimit(1)
                Text(error).font(.caption).foregroundStyle(Theme.paper).lineLimit(3)
            }
            Spacer(minLength: 0)
            Button("Lokale Fehlermeldung schließen", systemImage: "xmark") {
                commands.acknowledgeDeliveryStorageFailure(revision)
            }
            .labelStyle(.iconOnly).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            .frame(width: 32, height: 32)
            .buttonStyle(.plain)
            .accessibilityIdentifier("delivery.storage.dismiss")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.working.opacity(0.5)))
        .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("delivery.storage.error")
    }
}

struct DeliveryRow: View {
    let delivery: TrackedDelivery
    let state: DeliveryState
    /// Sent, read by the Mac, handed to the session (TC#59); a failure shows its reason instead.
    var progress: DeliveryProgress?
    @Environment(CompanionCommands.self) private var commands
    @State private var drag: CGFloat = 0

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            icon.frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(delivery.label).font(.footnote.weight(.semibold)).lineLimit(1)
                Text(stateText).font(.caption).foregroundStyle(stateTint).lineLimit(state.isFailure ? 3 : 2)
                if let progress, !state.isFailure {
                    DeliveryProgressBand(steps: progress.steps).padding(.top, 3)
                }
            }
            Spacer(minLength: 0)
            if commands.canRetry(delivery) {
                Button {
                    Task { await commands.retryDelivery(delivery.id) }
                } label: {
                    Text("Wiederholen")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.onColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Theme.action))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("delivery.retry")
            }
            Button("Ausblenden", systemImage: "xmark") { commands.dismissDelivery(delivery.id) }
                .labelStyle(.iconOnly).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(stateTint.opacity(0.5)))
        .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
        // Swiped up or aside, the row goes like with its close button.
        .offset(x: drag)
        .opacity(1 - min(abs(drag) / 240, 0.6))
        .gesture(DragGesture(minimumDistance: 12).onChanged { value in
            drag = abs(value.translation.width) > abs(value.translation.height) ? value.translation.width : 0
        }.onEnded { value in
            let swiped = abs(value.translation.width) > 80 || value.translation.height < -30
            withAnimation(.snappy) { drag = 0 }
            if swiped {
                commands.dismissDelivery(delivery.id)
            }
        })
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(delivery.label): \(stateText)")
        .accessibilityIdentifier("delivery." + delivery.id.uuidString)
    }

    @ViewBuilder private var icon: some View {
        switch state {
        case .sending: ProgressView()
        case .sent:
            Image(systemName: progress?.readAfter == nil ? "paperplane.fill" : "eye.fill").foregroundStyle(Theme.info)
        case .waitingForInput: Image(systemName: "hourglass").foregroundStyle(Theme.info)
        case .delivered: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.doneText)
        case .alreadyHandled: Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
        case .unclear: Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.paper)
        }
    }

    private var stateText: String {
        switch state {
        case .sending: String(localized: "Wird gesendet …")
        case .sent:
            if let after = progress?.readAfter?.formatted(.number.precision(.fractionLength(1))) {
                String(localized: "Vom Mac gelesen nach \(after) s · geht an die Session")
            } else {
                String(localized: "Gesendet · der Mac übernimmt gleich")
            }
        case .waitingForInput: String(
                localized: "Auf dem Mac angekommen · wartet, bis die Eingabe der Session frei ist",
            )
        case .delivered: String(localized: "Zugestellt · an die Session übergeben")
        case let .alreadyHandled(reason): reason
        case let .unclear(reason): String(localized: "Status unklar: \(reason)")
        case let .failed(reason, _): String(localized: "Nicht zugestellt: \(reason)")
        }
    }

    private var stateTint: Color {
        switch state {
        case .delivered: Theme.doneText
        case .failed, .unclear: Theme.paper
        default: .secondary
        }
    }
}

/// The three steps of a command's way, like the band under a chat message. Hidden from VoiceOver: the
/// words beside it say the same.
struct DeliveryProgressBand: View {
    let steps: [DeliveryProgress.Step]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(steps.indices, id: \.self) { index in
                Capsule().fill(color(steps[index])).frame(width: 18, height: 6)
            }
        }
        .animation(.easeOut(duration: 0.25), value: steps)
        .accessibilityHidden(true)
    }

    private func color(_ step: DeliveryProgress.Step) -> Color {
        switch step {
        case .off: Theme.trackOff
        case .done: steps.allSatisfy { $0 == .done } ? Theme.done : Theme.secondary
        case .waiting: Theme.working
        case .failed: Theme.action
        }
    }
}
