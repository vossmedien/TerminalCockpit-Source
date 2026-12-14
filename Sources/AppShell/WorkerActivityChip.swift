import CockpitInboxFeature
import DesignSystem
import ReleaseChannelFeature
import SwiftUI

/// The activity of a project, session or requester in words ("3 Worker · 1 Prozess"); a click opens
/// the same list everywhere, filtered to that scope.
struct WorkerActivityChip: View {
    let scope: WorkerActivity.Scope
    /// The list's heading, e.g. "Aktivität · vsmBooking".
    let title: String
    var font: Font = .caption.weight(.medium)
    @Environment(\.workerActivity) private var activity
    @State private var showsList = false

    var body: some View {
        let entries = activity.entries(for: scope)
        if let label = WorkerActivity.chipTitle(entries) {
            // The same entries the title counts: a chip naming only ready workers is not drawn as live.
            let isLive = entries.contains(where: \.isLiveOnChip)
            let tint = entries.contains { $0.isLiveOnChip && $0.status == .waiting } ? Color.orange : Color.accentColor
            Button { showsList.toggle() } label: {
                // Wraps instead of cutting off a kind in the narrow sidebar, only between the kinds;
                // the tile header scrolls instead.
                Text(Self.wrappingBetweenKinds(label))
                    .font(font).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(isLive ? AnyShapeStyle(tint) : AnyShapeStyle(.secondary))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(
                        isLive ? AnyShapeStyle(tint.opacity(0.14)) : AnyShapeStyle(.quaternary),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous),
                    )
            }
            .buttonStyle(.plain)
            .help(Self.help(label: label, detail: WorkerActivity.chipDetail(entries)))
            .accessibilityLabel(String(
                localized: "Aktivität: \(label)", bundle: .main,
            ) + (WorkerActivity.chipDetail(entries).map { " – \($0)" } ?? ""))
            .accessibilityHint(String(
                localized: "Öffnet die Liste mit Workern und Hintergrundprozessen.", bundle: .main,
            ))
            .cockpitPopover(isPresented: $showsList, arrowEdge: .trailing) {
                WorkerActivityList(scope: scope, title: title, dismiss: { showsList = false })
            }
        }
    }

    /// "1 Subagent" never breaks between the count and the word, only after a " · ".
    static func wrappingBetweenKinds(_ label: String) -> String {
        label.replacingOccurrences(of: " ", with: "\u{00A0}")
            .replacingOccurrences(of: "\u{00A0}·\u{00A0}", with: "\u{00A0}· ")
    }

    /// "2 Hintergrundprozesse · 1 Subagent", then what runs by name, then what a click does.
    static func help(label: String, detail: String?) -> String {
        [label, detail, String(localized: "Klicken zeigt die Liste.", bundle: .main)]
            .compactMap(\.self).joined(separator: "\n")
    }
}

extension WorkerActivity {
    /// What runs, by name, for the chip's tooltip and VoiceOver: "swift build (läuft), docs (bereit)
    /// und 2 weitere". At most three names, each shortened, so the tooltip stays one glance.
    static func chipDetail(_ entries: [Entry]) -> String? {
        let live = entries.filter(\.countsOnChip)
        guard !live.isEmpty else { return nil }
        let names = live.prefix(3).map { entry in
            let title = entry.title.count > 40 ? entry.title.prefix(39) + "…" : Substring(entry.title)
            return "\(title) (\(entry.status.title))"
        }.joined(separator: ", ")
        return live.count > 3
            ? String(localized: "\(names) und \(live.count - 3) weitere", bundle: .main)
            : names
    }
}
