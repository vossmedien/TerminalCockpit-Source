import SwiftUI

/// What a message's state means for the reader, once and in plain words. Colour only supports the
/// words; coral belongs to the state that is the user's turn.
struct ChatStatusPresentation: Equatable {
    enum Segment: Equatable {
        case off, progress, waiting, answered, failed
    }

    enum Action: Equatable {
        /// The Mac proved it did nothing with the message.
        case retry
        /// The words go back into the field; only the user decides whether they go out again.
        case takeOver
        case none
    }

    let segments: [Segment]
    let title: String
    var detail: String?
    var action = Action.none
    var symbol = "circle"
    var isFailed = false

    /// The Mac's own closing words; they stand for themselves and need no second reason.
    private static let closingReasons: Set<String> = ["Nicht angekommen", "Nicht beantwortet"]

    init(
        segments: [Segment], title: String, detail: String? = nil, action: Action = .none, symbol: String = "circle",
        isFailed: Bool = false,
    ) {
        self.segments = segments
        self.title = title
        self.detail = detail
        self.action = action
        self.symbol = symbol
        self.isFailed = isFailed
    }

    init(delivery: ChatDelivery, canRetry: Bool, isAwaitingAnswer: Bool = false) {
        switch delivery {
        case .sending:
            self.init(
                segments: [.progress, .off, .off, .off], title: String(localized: "Wird gesendet"), symbol: "arrow.up",
            )
        case .sent:
            self.init(
                segments: [.progress, .progress, .off, .off], title: String(localized: "Gesendet"), symbol: "checkmark",
            )
        case .received:
            self.init(
                segments: [.progress, .progress, .progress, .off],
                title: isAwaitingAnswer ? String(localized: "Angekommen · Antwort steht noch aus")
                    : String(localized: "Angekommen"),
                symbol: "checkmark.circle",
            )
        case let .accepted(reason):
            self.init(segments: [.waiting, .waiting, .waiting, .off], title: reason, symbol: "clock")
        case .answered:
            self.init(
                segments: [.answered, .answered, .answered, .answered], title: String(localized: "Beantwortet"),
                symbol: "checkmark.circle.fill",
            )
        case let .failed(reason):
            self.init(failure: reason, canRetry: canRetry)
        case let .unclear(reason):
            self.init(
                segments: [.waiting, .off, .waiting, .off], title: String(localized: "Unklar, bitte am Mac prüfen"),
                // Most reasons already say the same; only one that adds something stands behind it.
                detail: reason.localizedCaseInsensitiveContains("am Mac prüfen") ? nil : reason,
                symbol: "questionmark.circle",
            )
        }
    }

    private init(failure reason: String, canRetry: Bool) {
        let isClosing = Self.closingReasons.contains(reason)
        if canRetry {
            self.init(
                segments: [.failed, .failed, .off, .off],
                title: isClosing ? reason : String(localized: "Nicht beantwortet"), detail: isClosing ? nil : reason,
                action: .retry, symbol: "exclamationmark.triangle.fill", isFailed: true,
            )
        } else {
            self.init(
                segments: [.failed, .off, .off, .off],
                title: isClosing ? reason : String(localized: "Nicht zugestellt"), detail: isClosing ? nil : reason,
                // An answer that stayed out reached the Mac: the words are not lost, nothing to take over.
                action: reason == "Nicht beantwortet" ? .none : .takeOver,
                symbol: "exclamationmark.triangle.fill", isFailed: true,
            )
        }
    }
}

/// Four segments under a message. Hidden from VoiceOver: the words next to it say the same.
struct StatusBand: View {
    let segments: [ChatStatusPresentation.Segment]
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate

    var body: some View {
        HStack(spacing: 3) {
            ForEach(segments.indices, id: \.self) { index in
                Capsule().fill(color(segments[index])).frame(width: 18, height: 6)
            }
        }
        .animation(.easeOut(duration: 0.25), value: segments)
        .accessibilityHidden(true)
    }

    private func color(_ segment: ChatStatusPresentation.Segment) -> Color {
        switch segment {
        case .off: Theme.trackOff
        case .progress: Theme.secondary
        case .waiting: Theme.working
        case .answered: Theme.done
        case .failed: Theme.action
        }
    }
}

/// The only status a chat message has: band, words, and at most one thing to do. A long press on
/// the words opens what the Mac reported.
struct DeliveryLabel: View {
    let status: ChatStatusPresentation
    var retry: (() -> Void)?
    var takeOver: (() -> Void)?
    var showDetails: (() -> Void)?
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            HStack(spacing: 8) {
                if !status.isFailed {
                    StatusBand(segments: status.segments)
                }
                if differentiate {
                    Image(systemName: status.symbol).font(.footnote.weight(.bold)).accessibilityHidden(true)
                }
                Text(sentence).font(status.isFailed ? .subheadline.weight(.semibold) : .footnote.weight(.bold))
                    .foregroundStyle(tint).multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat.delivery")
            }
            if status.action == .retry, let retry {
                actionButton(String(localized: "Erneut senden"), symbol: "arrow.clockwise", action: retry)
            } else if status.action == .takeOver, let takeOver {
                actionButton(String(localized: "In Eingabe übernehmen"), symbol: "arrow.down.to.line", action: takeOver)
            }
            if let showDetails {
                Button("Details", action: showDetails).font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.secondary).frame(minHeight: 44)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("chat.delivery.details")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var sentence: String {
        [status.title, status.detail].compactMap(\.self).joined(separator: " · ")
    }

    private var tint: Color {
        if status.isFailed {
            return Theme.paper
        }
        // The band shows the waiting; amber words would read as an error.
        return status.segments.first == .answered ? Theme.doneText : Theme.secondary
    }

    private func actionButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.signal(.subheadline, .heavy)).foregroundStyle(Theme.onColor)
                .padding(.horizontal, 18).frame(minHeight: 48)
                .background(Capsule().fill(Theme.action))
        }
        .buttonStyle(.plain)
    }
}
