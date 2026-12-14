import DesignSystem
import Foundation
import SwiftUI

/// The status dot: an open arc while it works, an outlined "!" when it hangs, a hollow ring at rest,
/// otherwise a full dot with its glyph. The arc stands still here; a turn's ring turns in the motion
/// layer, so no SwiftUI animation lays out the window per frame.
struct CanvasStatusDot: View {
    let state: CanvasSignalState
    let size: CGFloat

    var body: some View {
        ZStack {
            switch state {
            case .working:
                Circle().trim(from: 0, to: 0.75)
                    .stroke(CockpitSignal.working, style: StrokeStyle(lineWidth: size * 0.16, lineCap: .round))
                    .rotationEffect(.degrees(-30))
                    .padding(size * 0.08)
            case .blocked:
                Circle().strokeBorder(CockpitSignal.actionText, lineWidth: max(1.5, size * 0.13))
                glyph(color: CockpitSignal.actionText)
            case .idle:
                Circle().strokeBorder(CockpitSignal.secondary, lineWidth: max(1, size * 0.1))
            case .stopped:
                Circle().fill(CockpitSignal.trackOff)
            case .waiting, .review, .done:
                Circle().fill(state.fill)
                glyph(color: CockpitSignal.onColor)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func glyph(color: Color) -> some View {
        Text(verbatim: state.glyph).font(.system(size: size * 0.62, weight: .black, design: .rounded))
            .foregroundStyle(color)
    }
}

/// Reads the separate Root-projected fields; runtimeDetail already includes confirmed extras.
enum CanvasRuntimeText {
    static func detail(_ session: CanvasSessionInput) -> String? {
        nonempty(session.runtimeDetail) ?? nonempty(session.reasoningEffort)
    }

    static func modelLine(_ session: CanvasSessionInput) -> String {
        [session.model, detail(session)].compactMap(\.self).joined(separator: " · ")
    }

    static func identity(_ session: CanvasSessionInput) -> String {
        [session.provider.rawValue, modelLine(session), session.account]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }
}

/// The detail line of the progress inspector (`ProgressInspector`): question, goal or last message.
struct CanvasDetailLine: View {
    let detail: CanvasDetail

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if let symbol = detail.symbol {
                Image(systemName: symbol).font(.caption).frame(width: 14)
            }
            Text(detail.text).lineLimit(2, reservesSpace: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
        .foregroundStyle(style)
        .help(detail.kind == .none ? "" : detail.text)
    }

    private var style: AnyShapeStyle {
        switch detail.kind {
        case .question: AnyShapeStyle(CanvasSessionStatus.question.color)
        case .none: AnyShapeStyle(.tertiary)
        case .goal, .message: AnyShapeStyle(.secondary)
        }
    }
}
