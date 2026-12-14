import CoreDomain
import DesignSystem
import SwiftUI

/// The tile header's open `Q<n>` (TC#226 slice A / TC#232): the lowest number, "+N" for more, all of them
/// in help and VoiceOver. Nothing when the tile asks nothing; the numbers come from `CockpitQuestionShortIDs`.
struct SessionQuestionShortIDBadge: View {
    let sessionID: SessionID

    var body: some View {
        let labels = CockpitQuestionShortIDs.shared.labels(for: sessionID)
        if let title = Self.title(labels) {
            let description = Self.description(labels)
            // Data, not costume: tabular monospaced digits, as on the question card.
            CockpitSignalBadge(title, systemImage: "questionmark.bubble", role: .decision)
                .fontDesign(.monospaced)
                .monospacedDigit()
                .fixedSize()
                .help(description)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(description)
        }
    }

    static func title(_ labels: [String]) -> String? {
        guard let first = labels.first else { return nil }
        return labels.count > 1 ? "\(first) +\(labels.count - 1)" : first
    }

    static func description(_ labels: [String]) -> String {
        let list = labels.joined(separator: ", ")
        let example = labels.first ?? ""
        return labels.count > 1
            ? String(localized: "Offene Rückfragen \(list) – Antwort per Nummer, etwa „\(example) ja“", bundle: .main)
            : String(localized: "Offene Rückfrage \(list) – Antwort per Nummer, etwa „\(example) ja“", bundle: .main)
    }
}
