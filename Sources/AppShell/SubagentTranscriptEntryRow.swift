import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

/// One step of a subagent's work in a chat-like timeline.
struct SubagentTranscriptEntryRow: View {
    let entry: OrchestrationTranscriptEntry
    /// A shell's or monitor's own state, which its output entry carries no exit code for.
    let outcome: SessionBackgroundWork.State?
    @State private var showsOutput: Bool

    init(entry: OrchestrationTranscriptEntry, expanded: Bool = false, outcome: SessionBackgroundWork.State? = nil) {
        self.entry = entry
        self.outcome = outcome
        _showsOutput = State(initialValue: expanded)
    }

    var body: some View {
        switch entry.kind {
        case .turn: turnHeader
        case .task: bubble(title: String(localized: "Auftrag", bundle: .main), tint: CockpitSignal.info, trailing: true)
        case .message:
            bubble(title: String(localized: "Ergebnis", bundle: .main), tint: CockpitSignal.doneText, trailing: false)
        case .progress: note(symbol: "ellipsis.bubble", tint: CockpitSignal.secondary)
        case .reasoning: note(symbol: "brain", tint: CockpitSignal.review)
        case .command: command
        case .fileChange: fileChanges
        }
    }

    private var turnHeader: some View {
        HStack(spacing: 8) {
            Rectangle().fill(CockpitSignal.stroke).frame(height: 1)
            HStack(spacing: 5) {
                if entry.isRunning {
                    Self.spinner
                }
                if let date = entry.date {
                    Text(date.formatted(date: .omitted, time: .shortened))
                }
                if let duration = entry.durationMs {
                    Text(verbatim: "· \(Self.duration(duration))")
                }
            }
            .font(.caption.monospacedDigit()).foregroundStyle(CockpitSignal.secondary).fixedSize()
            Rectangle().fill(CockpitSignal.stroke).frame(height: 1)
        }
        .padding(.vertical, 4)
    }

    private func bubble(title: String, tint: Color, trailing: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(tint)
            CockpitMarkdownText(entry.text).font(.callout).foregroundStyle(CockpitSignal.paper).textSelection(.enabled)
                .lineLimit(entry.kind == .task && !showsOutput ? 10 : nil)
            if entry.kind == .task, entry.text.count > 700 {
                Button(showsOutput
                    ? String(localized: "Weniger", bundle: .main)
                    : String(localized: "Ganzer Auftrag", bundle: .main)) { showsOutput.toggle() }
                    .buttonStyle(CockpitInlineButtonStyle()).font(.caption).foregroundStyle(CockpitSignal.info)
            }
        }
        .padding(12)
        .background(
            CockpitSignal.surfaceRaised,
            in: RoundedRectangle(cornerRadius: CockpitRadius.tile, style: .continuous),
        )
        .overlay { CockpitSignalOutline(radius: CockpitRadius.tile) }
        .frame(maxWidth: 620, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: trailing ? .trailing : .leading)
    }

    private func note(symbol: String, tint: Color) -> some View {
        Label {
            CockpitMarkdownText(entry.text).font(.callout).foregroundStyle(CockpitSignal.secondary)
                .textSelection(.enabled)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
        .padding(.leading, 4)
    }

    private var command: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                commandStatus
                Text(entry.text).font(.callout.monospaced()).foregroundStyle(CockpitSignal.paper)
                    .lineLimit(showsOutput ? nil : 2)
                    .textSelection(.enabled)
                Spacer(minLength: 6)
                if let duration = entry.durationMs {
                    Text(Self.duration(duration)).font(.caption.monospacedDigit())
                        .foregroundStyle(CockpitSignal.secondary)
                }
                if entry.detail != nil {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { showsOutput.toggle() }
                    } label: {
                        Image(systemName: showsOutput ? "chevron.down" : "chevron.right").font(.caption)
                    }
                    .buttonStyle(CockpitIconButtonStyle()).foregroundStyle(CockpitSignal.secondary)
                    .help(String(localized: "Ausgabe", bundle: .main))
                    .accessibilityLabel(String(localized: "Ausgabe", bundle: .main))
                }
            }
            if showsOutput, let detail = entry.detail {
                Text(detail).font(.caption.monospaced()).textSelection(.enabled)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        CockpitSignal.surface,
                        in: RoundedRectangle(cornerRadius: CockpitRadius.control, style: .continuous),
                    )
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(
            CockpitSignal.surfaceRaised,
            in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
        )
    }

    @ViewBuilder
    private var commandStatus: some View {
        if entry.isRunning {
            Self.spinner
        } else if let outcome, outcome != .finished {
            Image(systemName: outcome == .failed ? "xmark.circle.fill" : "minus.circle.fill")
                .foregroundStyle(outcome == .failed ? CockpitSignal.actionText : CockpitSignal.secondary)
                .help(outcome.title).accessibilityLabel(outcome.title)
        } else if let exit = entry.exitCode, exit != 0 {
            Label(String(localized: "Exit \(exit)", bundle: .main), systemImage: "xmark.circle.fill")
                .labelStyle(.iconOnly).foregroundStyle(CockpitSignal.actionText)
                .help(String(localized: "Exit \(exit)", bundle: .main))
        } else {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(CockpitSignal.doneText)
                .accessibilityLabel(String(localized: "Erledigt", bundle: .main))
        }
    }

    private var fileChanges: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "doc.badge.gearshape").foregroundStyle(CockpitSignal.info)
            FlowChips(paths: entry.text.split(separator: "\n").map(String.init))
            if entry.isRunning {
                Self.spinner
            }
        }
    }

    /// A 12-pt spinner; the Signal styles carry their own heights instead of a control size.
    private static var spinner: some View {
        ProgressView().scaleEffect(0.4).frame(width: 12, height: 12)
    }

    static func duration(_ milliseconds: Int) -> String {
        Duration.milliseconds(milliseconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
    }
}

private struct FlowChips: View {
    let paths: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(paths, id: \.self) { path in
                Text(URL(fileURLWithPath: path).lastPathComponent)
                    .font(.caption.monospaced()).foregroundStyle(CockpitSignal.paper)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(CockpitSignal.surfaceRaised, in: Capsule())
                    .help(path)
            }
        }
    }
}
