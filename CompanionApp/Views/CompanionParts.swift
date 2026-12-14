import CompanionAPI
import SwiftUI

extension CompanionSync {
    /// An offline Mac without a confirmed pair is not "offline": it will not mirror until both pair.
    func connectionText(online: Bool, now: Date, needsPairing: Bool = false) -> String {
        if needsPairing, !online {
            return String(localized: "Nicht gekoppelt · in den Einstellungen „Mit Mac koppeln“")
        }
        guard let beat = heartbeat else {
            return isAccountAvailable
                ? String(localized: "Noch keine Verbindung zum Mac")
                : String(localized: "iCloud nicht angemeldet")
        }
        if online {
            let seconds = max(0, Int(now.timeIntervalSince(lastRefresh ?? beat.sentAt)))
            return String(localized: "\(beat.macName) verbunden · vor \(seconds) s")
        }
        return Self.staleConnectionText(for: beat)
    }

    /// A stale CloudKit heartbeat only proves that this iPhone has not refreshed recently. It cannot
    /// prove that the Mac is offline: iOS may defer background refreshes while the app is suspended.
    static func staleConnectionText(for heartbeat: CompanionHeartbeat) -> String {
        let timestamp = heartbeat.sentAt.formatted(date: .omitted, time: .shortened)
        return String(localized: "Mac-Status nicht aktuell · letzter Abgleich \(timestamp)")
    }
}

/// Mac name with a status dot and freshness, for the settings.
struct ConnectionLine: View {
    @Environment(CompanionSync.self) private var sync
    @Environment(CompanionEnvironment.self) private var environment

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let online = sync.isMacOnline(now: context.date)
            HStack(spacing: 10) {
                Circle()
                    .fill(online ? Theme.done : Theme.working)
                    .frame(width: 10, height: 10)
                Text(sync.connectionText(
                    online: online, now: context.date, needsPairing: environment.hasActivePair == false,
                ))
                .font(.subheadline.weight(.medium))
                .compactLine()
                Spacer(minLength: 0)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// "Mac verbunden" in the corner of "Jetzt"; the seconds stay in the settings. Never shows cached
/// data as current.
struct ConnectionPill: View {
    @Environment(CompanionSync.self) private var sync
    @Environment(CompanionEnvironment.self) private var environment

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let online = sync.isMacOnline(now: context.date)
            HStack(spacing: 7) {
                Circle().fill(online ? Theme.done : Theme.working).frame(width: 9, height: 9)
                    .accessibilityHidden(true)
                Text(online ? Self.onlineText(direct: environment.lane.isDirect) : sync.connectionText(
                    online: online, now: context.date, needsPairing: environment.hasActivePair == false,
                ))
                .lineLimit(2)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Theme.paper)
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(Capsule().fill(Theme.surface))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("now.connection")
        }
    }

    /// "direkt" only while the lane through the tailnet is open and the Mac listens on it.
    static func onlineText(direct: Bool) -> String {
        direct ? String(localized: "Mac verbunden · direkt") : String(localized: "Mac verbunden")
    }
}

/// The Mac's shared status in the iPhone's words: symbol plus text, never colour alone.
struct SessionStatusStyle {
    let label: String
    let symbol: String
    let tint: Color
}

extension CompanionSessionSnapshot {
    /// From `displayState`, so a snapshot of an older Mac still reads right ("Bereit", not "wartet").
    var statusStyle: SessionStatusStyle {
        switch displayState {
        case .working: .init(label: String(localized: "arbeitet"), symbol: "circle.dotted.circle", tint: Theme.doneText)
        case .subagents:
            .init(
                label: String(localized: "Subagenten (\(subagents ?? 1))"),
                symbol: "circle.lefthalf.filled",
                tint: Theme.doneText,
            )
        case .background:
            .init(
                label: String(localized: "Hintergrund (\(backgroundTasks ?? 1))"),
                symbol: "circle.dashed",
                tint: Theme.doneText,
            )
        case .waiting where status == .approval:
            .init(label: String(localized: "Freigabe"), symbol: "hand.raised", tint: Theme.actionText)
        case .waiting: .init(
                label: String(localized: "Rückfrage"), symbol: "questionmark.bubble", tint: Theme.actionText,
            )
        case .ready: .init(label: String(localized: "Bereit"), symbol: "circle", tint: Theme.info)
        case .done: .init(label: String(localized: "Fertig"), symbol: "checkmark.circle", tint: Theme.info)
        case .limited: .init(label: String(localized: "Limit erreicht"), symbol: "hourglass", tint: .secondary)
        case .checking: .init(label: String(localized: "wird ermittelt"), symbol: "circle.dotted", tint: .secondary)
        case .unavailable: .init(
                label: String(localized: "Live-Status nicht verfügbar"),
                symbol: "wifi.exclamationmark",
                tint: .secondary,
            )
        case .stopped: .init(label: String(localized: "gestoppt"), symbol: "stop.circle", tint: .secondary)
        case .failed: .init(
                label: String(localized: "Fehler"),
                symbol: "exclamationmark.triangle",
                tint: Theme.workingText,
            )
        case .blocked: .init(
                label: String(localized: "Goal blockiert"),
                symbol: "exclamationmark.circle",
                tint: Theme.workingText,
            )
        case .paused: .init(label: String(localized: "Ziel pausiert"), symbol: "pause.circle", tint: .secondary)
        }
    }

    var goalStatusStyle: SessionStatusStyle? {
        guard let goalStatus else { return nil }
        return switch goalStatus.lowercased() {
        case "active":
            .init(label: String(localized: "Ziel aktiv"), symbol: "target", tint: Theme.done)
        case "paused":
            .init(label: String(localized: "Ziel pausiert"), symbol: "pause.circle", tint: .secondary)
        case "complete", "completed":
            .init(label: String(localized: "Ziel erfüllt"), symbol: "checkmark.seal", tint: Theme.info)
        case "blocked":
            .init(label: String(localized: "Ziel blockiert"), symbol: "exclamationmark.circle", tint: Theme.workingText)
        case "budgetlimited", "usagelimited", "limited":
            .init(label: String(localized: "Ziel-Limit erreicht"), symbol: "hourglass", tint: .secondary)
        default:
            nil
        }
    }

    /// The main agent, its subagents or its background work run.
    var isBusy: Bool {
        displayState.isBusy
    }
}

/// Status is always symbol plus text, never colour alone.
struct StatusBadge: View {
    let session: CompanionSessionSnapshot

    var body: some View {
        let style = session.statusStyle
        Label(style.label, systemImage: style.symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(style.tint)
            .labelStyle(.titleAndIcon)
    }
}

struct QuotaBar: View {
    let quota: Double?

    var body: some View {
        if let quota {
            HStack(spacing: 6) {
                ProgressView(value: min(max(quota, 0), 1))
                    .tint(quota < 0.15 ? Theme.working : Theme.done)
                    .frame(width: 56)
                Text(quota, format: .percent.precision(.fractionLength(0)))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text("Kontingent \(Int(quota * 100)) Prozent"))
        }
    }
}

extension CompanionQuestion.Route {
    var badge: String {
        switch self {
        case .orchestration: String(localized: "Orchestrator")
        case .terminal: String(localized: "Terminal")
        case .macOnly: String(localized: "Auf dem Mac")
        case .delegation: String(localized: "Delegation")
        }
    }
}

/// Shows what the Mac did with a command the user sent from this screen. An answer the Mac holds
/// until the session's input is free says so, instead of looking lost for minutes.
struct CommandOutcomeLine: View {
    let result: CompanionCommandResult?
    let isPending: Bool
    var isAccepted = false

    var body: some View {
        if let result {
            if result.outcome == .executed {
                Label("Auf dem Mac ausgeführt", systemImage: "checkmark.circle")
                    .foregroundStyle(Theme.doneText)
            } else if result.waitsForFreeInput == true {
                // Queued on the Mac, not refused; the final result replaces this one.
                Label("Angekommen · wartet auf freie Eingabe …", systemImage: "hourglass")
                    .foregroundStyle(.secondary)
            } else {
                Label(result.reason?.label ?? String(localized: "Abgelehnt"), systemImage: "xmark.octagon")
                    .foregroundStyle(Theme.paper)
            }
        } else if isPending, isAccepted {
            Label("Angekommen · wartet auf freie Eingabe …", systemImage: "hourglass")
                .foregroundStyle(.secondary)
        } else if isPending {
            Label("Gesendet · wartet auf den Mac …", systemImage: "checkmark")
                .foregroundStyle(.secondary)
        }
    }
}

/// Shown from the tap until the command is stored in iCloud, so sending is never silent.
struct SendingLine: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Wird gesendet …")
        }
        .foregroundStyle(.secondary)
    }
}
