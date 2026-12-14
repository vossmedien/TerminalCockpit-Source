import CockpitInboxFeature
import CoreDomain
import ReleaseChannelFeature
import SwiftUI

/// Everything a session runs besides its turn, and the workers it handed work to, as the same
/// activity chip and list as in the sidebar.
struct SessionBackgroundBadge: View {
    let sessionID: SessionID
    var title = String(localized: "Aktivität dieser Session", bundle: .main)

    var body: some View {
        WorkerActivityChip(scope: .session(sessionID), title: title)
    }
}

/// "⧗2 ⑂3": running shells and monitors, running subagents; while nothing runs, how many ended
/// lately and how many known subagents wait for their next task.
struct SessionBackgroundCounts: View {
    let background: Int
    let subagents: Int
    let ended: Int
    let idle: Int

    init(work: SessionBackgroundWork) {
        background = work.runningBackground
        subagents = work.runningSubagents
        ended = work.items.count { $0.hasEnded && $0.parentID == nil }
        idle = work.items.count { $0.state == .idle }
    }

    var isRunning: Bool {
        background > 0 || subagents > 0
    }

    var body: some View {
        HStack(spacing: 6) {
            if background > 0 {
                pair("hourglass", background)
            }
            if subagents > 0 {
                pair("arrow.triangle.branch", subagents)
            }
            if !isRunning, idle > 0 {
                pair("arrow.triangle.branch", idle)
            }
            if !isRunning, ended > 0 {
                pair("clock.arrow.circlepath", ended)
            }
        }
        .lineLimit(1)
    }

    /// What the chip shows, in words: for its tooltip and VoiceOver.
    func label(isStale: Bool = false) -> String {
        var parts: [String] = []
        if background > 0 {
            parts.append(String(localized: "Shells & Monitore (\(background))", bundle: .main))
        }
        if subagents > 0 {
            parts.append(String(localized: "Subagenten arbeiten (\(subagents))", bundle: .main))
        }
        if !isRunning, idle > 0 {
            parts.append(String(localized: "Subagenten bereit (\(idle))", bundle: .main))
        }
        if !isRunning, ended > 0 {
            parts.append(String(localized: "Zuletzt beendet (\(ended))", bundle: .main))
        }
        let stale = isStale ? String(localized: " · Stand möglicherweise veraltet", bundle: .main) : ""
        return parts.joined(separator: " · ") + stale
    }

    private func pair(_ symbol: String, _ count: Int) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol)
            Text(verbatim: "\(count)").monospacedDigit()
        }
    }
}

extension SessionBackgroundWork.Kind {
    var title: String {
        switch self {
        case .shell: String(localized: "Shell", bundle: .main)
        case .monitor: String(localized: "Monitor", bundle: .main)
        case .subagent: String(localized: "Subagent", bundle: .main)
        case .workflow: String(localized: "Workflow", bundle: .main)
        case .external: String(localized: "Weitere Aufgaben", bundle: .main)
        }
    }

    var symbol: String {
        switch self {
        case .shell: "terminal"
        case .monitor: "eye"
        case .subagent: "arrow.triangle.branch"
        case .workflow: "flowchart"
        case .external: "puzzlepiece.extension"
        }
    }
}

extension SessionBackgroundWork.State {
    var title: String {
        switch self {
        case .running: String(localized: "Läuft", bundle: .main)
        case .idle: String(localized: "Bereit", bundle: .main)
        case .unknown: String(localized: "Status unbekannt", bundle: .main)
        case .finished: String(localized: "Beendet", bundle: .main)
        case .failed: String(localized: "Fehlgeschlagen", bundle: .main)
        case .stopped: String(localized: "Gestoppt", bundle: .main)
        case .expired: String(localized: "Abgelaufen", bundle: .main)
        }
    }
}
