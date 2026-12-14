import CockpitInboxFeature
import CoreDomain
import DesignSystem
import ProjectFeature
import ReleaseChannelFeature
import SwiftUI

/// Release channel of the shown project (ADR 0041): who owns the release, the queue and the current
/// candidate. Read-only; changes go through the cockpit_release_* tools. Hidden for projects that
/// never used the channel or when it is idle; commits on the base that no delivery contains keep it
/// visible even with an empty queue (TC#212).
struct ProjectReleaseChannelStrip: View {
    let projectPath: String
    let sessions: [WorkspaceSession]
    @State private var summary: ReleaseChannelSummary?

    var body: some View {
        Group {
            if let summary, !summary.isIdle {
                let title = Self.title(summary, holder: holderName(summary.holder))
                // `.neutral`, not `.release`: the title already starts with "Release", the role would repeat it.
                CockpitSignalBand(role: summary.candidatePhase == .rejected ? .error : .neutral, title: title) {
                    Menu {
                        menuContent(summary)
                    } label: {
                        Label(String(localized: "Details", bundle: .main), systemImage: symbol(summary))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("project.release-channel")
                }
                .help(title)
            }
        }
        .task(id: projectPath) { await refresh() }
    }

    /// Polls the file-backed channel off the main actor; 20 s is enough for lease/queue changes.
    private func refresh() async {
        // Abfrageschleife: 20 s je Streifen, Kanalspeicher ohne Signal; Ablösung wäre Verzeichnismonitor plus Timer zum Lease-Ende.
        while !Task.isCancelled {
            let path = projectPath
            summary = await Task.detached(priority: .utility) {
                await CockpitReleaseQueueWatch.summary(projectPath: path)
            }.value
            try? await Task.sleep(for: .seconds(20))
        }
    }

    @ViewBuilder
    private func menuContent(_ summary: ReleaseChannelSummary) -> some View {
        Section(String(localized: "Release-Besitz", bundle: .main)) {
            if let holder = summary.holder, let until = summary.leaseExpiresAt {
                Text(verbatim: "\(holderName(holder)) · bis \(until.formatted(date: .omitted, time: .shortened))")
            } else {
                Text(String(localized: "Frei", bundle: .main))
            }
        }
        if let label = summary.candidateLabel, let phase = summary.candidatePhaseName {
            Section(String(localized: "Kandidat", bundle: .main)) {
                Text(verbatim: "\(label) · \(phase)"
                    + (summary.candidateHead.map { " · \($0)" } ?? ""))
                if let activity = summary.buildActivityLine() {
                    Text(verbatim: activity)
                }
                if let reason = summary.candidateReason {
                    Text(verbatim: reason)
                }
            }
        }
        if let line = Self.undeliveredLine(summary) {
            Section(String(localized: "Ausgeliefert", bundle: .main)) {
                Text(verbatim: line)
            }
        }
        Section(String(localized: "Warteschlange", bundle: .main)) {
            if summary.entries.isEmpty {
                Text(String(localized: "Leer", bundle: .main))
            } else {
                ForEach(summary.entries) { entry in
                    Text(verbatim: "\(entry.branch) @ \(entry.commit) · \(entry.owner)"
                        + " · seit \(entry.enqueuedAt.formatted(date: .omitted, time: .shortened))"
                        + (entry.inCandidate ? " · im Kandidaten" : "")
                        + (entry.lastRejection.map { " · zuletzt: \($0)" } ?? ""))
                }
            }
        }
    }

    private func holderName(_ holder: String?) -> String {
        guard let holder else { return "" }
        let raw = holder.hasPrefix("session:") ? String(holder.dropFirst("session:".count)) : holder
        if let id = UUID(uuidString: raw), let session = sessions.first(where: { $0.id.rawValue == id }) {
            return session.session
        }
        return raw.count > 12 ? String(raw.prefix(8)) : raw
    }

    private func symbol(_ summary: ReleaseChannelSummary) -> String {
        summary.candidatePhase == .rejected ? "exclamationmark.triangle" : "shippingbox"
    }

    static func title(_ summary: ReleaseChannelSummary, holder: String) -> String {
        var parts = [summary.holder == nil ? "Release frei" : "Release: \(holder)"]
        if !summary.entries.isEmpty {
            parts.append("\(summary.entries.count) in Schlange")
        }
        if let label = summary.candidateLabel, summary.candidatePhase != .delivered,
           let phase = summary.candidatePhaseName {
            parts.append("Kandidat \(label) \(phase)")
        }
        if let count = summary.undeliveredCommits, count > 0 {
            parts.append("\(count) Commits nicht geliefert")
        }
        return parts.joined(separator: " · ")
    }

    /// The backlog against the last delivery: what is on the base but not in its build head.
    static func undeliveredLine(_ summary: ReleaseChannelSummary) -> String? {
        guard let count = summary.undeliveredCommits, count > 0, let label = summary.deliveredLabel,
              let head = summary.deliveredHead else { return nil }
        return "\(count) Commits auf \(summary.baseRef ?? "Basis") nicht in Kandidat \(label) (\(head))"
    }
}
