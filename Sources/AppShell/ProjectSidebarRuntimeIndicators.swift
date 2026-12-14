import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import ReleaseChannelFeature
import SwiftUI

/// A projection of already observed values. No reader, poll or runtime control lives here.
struct ProjectSidebarRuntimeSummary {
    private struct Entry {
        let name: String
        let status: String
        let running: Bool
        let info: SessionRuntimeInfo
        let knowsFast: Bool

        var settings: String {
            ([info.model] + [info.effort].compactMap(\.self)).joined(separator: " · ")
        }

        var helpText: String {
            let source = info.isLive
                ? String(localized: "Live", bundle: .main) : String(localized: "Konfiguriert", bundle: .main)
            let fast = if !knowsFast {
                String(localized: "Fast: Unbekannt", bundle: .main)
            } else if info.confirmedFast == true {
                String(localized: "Fast: An", bundle: .main)
            } else {
                String(localized: "Fast: Aus", bundle: .main)
            }
            return "\(name) · \(status) · \(source): \(info.label) · \(fast)"
        }
    }

    private var all: [Entry] = []
    private var displayed: [Entry] = []

    init() {}

    init(
        sessions: [WorkspaceSession], info: [SessionID: SessionRuntimeInfo],
        isRunning: (WorkspaceSession) -> Bool, status: ((WorkspaceSession) -> SessionStatus)?,
    ) {
        all = sessions.map { session in
            Self.entry(session, observed: info[session.id], running: isRunning(session), status: status?(session))
        }
        let active = all.filter(\.running)
        displayed = active.isEmpty ? all : active
    }

    private static func entry(
        _ session: WorkspaceSession, observed: SessionRuntimeInfo?, running: Bool, status: SessionStatus?,
    ) -> Entry {
        // A stopped process cannot make an old observation live; fall back to launch settings.
        let usable = observed.flatMap { running || !$0.isLive ? $0 : nil }
        let configured = SessionRuntimeInfo(
            model: session.model,
            effort: ["", "Standard", "ultracode"].contains(session.reasoning) ? nil : session.reasoning,
            ultracode: session.reasoning == "ultracode",
        )
        let stopped = String(localized: "Beendet", bundle: .main)
        return Entry(
            name: "\(session.session) · \(session.account)",
            status: status?.title ?? (running ? session.activity.title : stopped),
            running: running, info: usable ?? configured, knowsFast: usable?.confirmedFast != nil,
        )
    }

    var fastCount: Int {
        displayed.count { $0.info.confirmedFast == true }
    }

    var hasSessions: Bool {
        !displayed.isEmpty
    }

    var fastShare: String {
        displayed.count > 1 ? "\(fastCount)/\(displayed.count)" : ""
    }

    var title: String {
        guard let first = displayed.first else { return "" }
        return if Set(displayed.map(\.info.model)).count > 1 {
            String(localized: "Verschiedene Modelle", bundle: .main)
        } else if Set(displayed.map(\.info.effort)).count > 1 {
            "\(first.info.model) · " + String(localized: "Verschiedene Denkstufen", bundle: .main)
        } else if Set(displayed.compactMap(\.info.confirmedFast)).count > 1
            || Set(displayed.map(\.info.ultracode)).count > 1 {
            String(localized: "Verschiedene Einstellungen", bundle: .main)
        } else {
            first.settings
        }
    }

    var helpText: String {
        guard hasSessions else { return "" }
        let share = String(localized: "Fast: \(fastCount)/\(displayed.count)", bundle: .main)
        let fast = if fastCount > 0 {
            displayed.allSatisfy(\.knowsFast)
                ? share : share + " · " + String(localized: "Fast: Nicht bestätigt", bundle: .main)
        } else if displayed.allSatisfy(\.knowsFast) {
            String(localized: "Fast: Aus", bundle: .main)
        } else {
            String(localized: "Fast: Nicht bestätigt", bundle: .main)
        }
        let scope = displayed.contains(where: \.running)
            ? String(localized: "Aktive Sessions", bundle: .main)
            : String(localized: "Konfigurierte Sessions", bundle: .main)
        return (["\(scope) · \(title) · \(fast)"] + all.map(\.helpText)).joined(separator: "\n")
    }
}

/// The quiet third line; interaction and the existing activity line remain on the project row.
struct ProjectSidebarRuntimeIndicators: View {
    let summary: ProjectSidebarRuntimeSummary

    var body: some View {
        if summary.hasSessions {
            HStack(spacing: 5) {
                Text(verbatim: summary.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if summary.fastCount > 0 {
                    Image(systemName: "bolt.fill").foregroundStyle(CockpitSignal.workingText)
                    if !summary.fastShare.isEmpty {
                        Text(verbatim: summary.fastShare).fixedSize()
                    }
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .help(summary.helpText)
            .accessibilityHidden(true)
        }
    }
}
