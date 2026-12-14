import CockpitInboxFeature
import DesignSystem
import ReleaseChannelFeature
import SwiftUI

/// A worker, process or subagent: what it is, its state, model, one line of context and how long
/// it runs. The row opens it; a reported worker also offers the requester with its report.
struct WorkerActivityRow: View {
    let entry: WorkerActivity.Entry
    let open: () -> Void
    var openReport: (() -> Void)?

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Button(action: open) {
                HStack(alignment: .center, spacing: 10) {
                    Circle().fill(entry.status.signalDot).frame(width: 8, height: 8).accessibilityHidden(true)
                    Image(systemName: entry.kind.symbol).frame(width: 18).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(entry.title).font(.callout.weight(.semibold)).lineLimit(1)
                            WorkerActivityStatusBadge(status: entry.status)
                        }
                        Text(entry.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if let model = entry.model {
                        Text(model).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if let started = entry.startedAt {
                        Text(started, style: .relative).font(.caption).monospacedDigit()
                            .foregroundStyle(.secondary).frame(minWidth: 52, alignment: .trailing)
                    }
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(entry.item == nil ? String(localized: "Zur Kachel springen", bundle: .main)
                : String(localized: "Ausgabe oder Transkript öffnen", bundle: .main))
            if let openReport {
                Button(String(localized: "Bericht", bundle: .main), action: openReport)
                    .controlSize(.small)
                    .help(String(localized: "Auftraggeber mit dem Bericht öffnen", bundle: .main))
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(
            localized: "\(entry.kind.title): \(entry.title), \(entry.status.title)", bundle: .main,
        ))
    }
}

struct WorkerActivityStatusBadge: View {
    let status: WorkerActivity.Status

    var body: some View {
        Text(status.title)
            .font(.caption2.weight(.medium)).lineLimit(1).fixedSize()
            .foregroundStyle(status.signalText)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(status.signalDot.opacity(0.16), in: Capsule())
    }
}

extension WorkerActivity.Status {
    /// Signal status dot: coral for "you are up", amber working, mint done.
    var signalDot: Color {
        switch self {
        case .waiting, .blocked: CockpitSignal.action
        case .running: CockpitSignal.working
        case .done: CockpitSignal.done
        case .idle, .ended, .unknown: CockpitSignal.secondary
        }
    }

    /// Text variants with contrast on card and raised surfaces.
    var signalText: Color {
        switch self {
        case .waiting, .blocked: CockpitSignal.actionText
        case .running: CockpitSignal.workingText
        case .done: CockpitSignal.doneText
        case .idle, .ended, .unknown: CockpitSignal.secondary
        }
    }
}
