import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import ReleaseChannelFeature
import SwiftUI

/// The viewer's heading: what runs, as which kind, in which state, since when and for whom.
struct SubagentDetailHeader: View {
    let title: String
    let facts: SubagentDetailFacts

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: facts.kind.symbol).foregroundStyle(CockpitSignal.secondary)
                Text(title).font(.cockpitSignal(.title3)).foregroundStyle(CockpitSignal.paper)
                    .lineLimit(2).truncationMode(.middle)
                    .help(title).copyableText(title)
            }
            HStack(spacing: 6) {
                ForEach([facts.kind.title, facts.role].compactMap(\.self), id: \.self) {
                    CockpitSignalBadge($0)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: CockpitSpacing.medium, verticalSpacing: 3) {
                row(String(localized: "Status", bundle: .main)) {
                    HStack(spacing: 5) {
                        CockpitSignalRoleMark(role)
                        Text(facts.state.title).foregroundStyle(role == .error ? role.text : CockpitSignal.paper)
                    }
                }
                row(String(localized: "Start", bundle: .main)) {
                    Text(facts.timing(now: Date())).monospacedDigit()
                }
                row(String(localized: "Session", bundle: .main)) { Text(facts.session).lineLimit(1) }
                if let lastActivity = facts.lastActivity {
                    row(String(localized: "Letzte Aktivität", bundle: .main)) {
                        Text(lastActivity, format: .relative(presentation: .named))
                    }
                }
                if let model = facts.model, !model.isEmpty {
                    row(String(localized: "Modell", bundle: .main)) { Text(verbatim: model).lineLimit(1) }
                }
            }
            .font(.caption)
            if facts.hasFailed {
                Label(
                    String(localized: "Fehlgeschlagen – die letzte Ausgabe unten nennt den Grund.", bundle: .main),
                    systemImage: "exclamationmark.triangle.fill",
                )
                .font(.caption).foregroundStyle(CockpitSignal.actionText)
            }
        }
    }

    /// Running is work in progress, idle waits for its next task, finished is done; the word stands beside it.
    private var role: CockpitSignal.Role {
        switch facts.state {
        case .running: .working
        case .failed: .error
        case .idle: .info
        case .finished: .done
        case .unknown, .stopped, .expired: .muted
        }
    }

    private func row(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        GridRow {
            Text(label).foregroundStyle(CockpitSignal.secondary)
            value()
        }
    }
}

/// Name, kind, status, start and runtime, and the session a process or subagent runs in, in words.
struct SubagentDetailFacts: Equatable {
    let kind: SessionBackgroundWork.Kind
    let state: SessionBackgroundWork.State
    let startedAt: Date?
    let lastActivity: Date?
    let session: String
    let role: String?
    let model: String?

    /// `live` is the item as the activity monitor knows it now and `transcript` the viewer's latest
    /// read; what the target carried when it was opened stands in only before the first read.
    init(
        target: SubagentViewerTarget, live: SessionBackgroundWork.Item?,
        transcript: OrchestrationSubagentTranscript?, sessionTitle: String?,
    ) {
        let item = live ?? target.item
        kind = item?.kind ?? .subagent
        state = if let live {
            live.state
        } else if let transcript {
            transcript.isTurnActive ? .running : Self.state(ofNative: transcript.status)
        } else {
            target.item?.state ?? Self.state(ofNative: target.child.status)
        }
        startedAt = item?.startedAt
        // An item without an event has not reported since its start; the start says that already.
        lastActivity = item.map(\.lastEventAt) ?? target.child.updatedAt
        session = sessionTitle ?? String(
            localized: "Session \(String(target.sessionID.rawValue.uuidString.prefix(6)))", bundle: .main,
        )
        role = target.child.role
        model = kind == .subagent || kind == .workflow
            ? [target.child.model, target.child.reasoningEffort].compactMap(\.self).joined(separator: " · ")
            : nil
    }

    var hasFailed: Bool {
        state == .failed
    }

    /// "14:02 · läuft seit 12 min", else the start alone: an item knows its last event, not its end,
    /// so an ended one shows no runtime. Or that the start is unknown.
    func timing(now: Date) -> String {
        guard let startedAt else { return String(localized: "Start unbekannt", bundle: .main) }
        let start = Calendar.current.isDate(startedAt, inSameDayAs: now)
            ? startedAt.formatted(date: .omitted, time: .shortened)
            : startedAt.formatted(date: .abbreviated, time: .shortened)
        guard state == .running else { return start }
        let runtime = Self.duration(now.timeIntervalSince(startedAt))
        return String(localized: "\(start) · läuft seit \(runtime)", bundle: .main)
    }

    /// Everything the header shows, in its order, for VoiceOver.
    func accessibilityLabel(title: String, now: Date) -> String {
        let summary = String(
            localized: "\(kind.title) \(title), Status \(state.title), \(timing(now: now)), Session \(session)",
            bundle: .main,
        )
        var parts = [summary]
        if let role {
            parts.append(String(localized: "Rolle \(role)", bundle: .main))
        }
        if let lastActivity {
            let relative = lastActivity.formatted(.relative(presentation: .named))
            parts.append(String(localized: "Letzte Aktivität \(relative)", bundle: .main))
        }
        if let model, !model.isEmpty {
            parts.append(String(localized: "Modell \(model)", bundle: .main))
        }
        return parts.joined(separator: ", ")
    }

    static func duration(_ seconds: TimeInterval) -> String {
        Duration.seconds(max(0, seconds.rounded())).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2),
        )
    }

    /// A native child as the orchestration reports it.
    private static func state(ofNative status: String) -> SessionBackgroundWork.State {
        switch status {
        case "active": .running
        case "idle": .idle
        case "systemError": .failed
        default: .unknown
        }
    }
}
