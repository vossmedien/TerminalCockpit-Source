import CockpitInboxFeature
import CoreDomain
import DesignSystem
import ProjectFeature
import SwiftUI

/// "Kosten nach Klasse × Modell" (D5): finished delegations grouped by task class, model and
/// worker rule profile, with median tokens per kind and the lead's acceptance rate.
struct DelegationCostByClassSection: View {
    @State private var groups: [DelegationCostGroup]?

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
            Text(String(localized: "Kosten nach Klasse × Modell", bundle: .main)).font(.headline)
            if let groups, groups.isEmpty {
                Text(String(localized: "Noch keine gemessene Delegation.", bundle: .main))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let groups, !groups.isEmpty {
                Text(String(
                    localized: "Median neu · Cache-Read · Cache-Write · Ausgabe; Abnahme durch den Lead",
                    bundle: .main,
                ))
                .font(.caption).foregroundStyle(.secondary)
                ForEach(groups) { group in
                    row(group)
                }
            }
        }
        .task {
            groups = await Task.detached(priority: .utility) {
                DelegationCostGroup.aggregate(DelegationInbox.standard.recentReceipts(limit: 1000))
            }.value
        }
    }

    private func row(_ group: DelegationCostGroup) -> some View {
        HStack(spacing: CockpitSpacing.small) {
            Text(group.key.taskClass).frame(minWidth: 80, alignment: .leading)
            Text(group.key.model + (group.key.effort == "?" ? "" : " (\(group.key.effort))")).lineLimit(1)
            Text(Self.profileTitle(group.key.profile)).foregroundStyle(.secondary)
            Spacer()
            Text("n \(group.count) (\(group.measured))").monospacedDigit()
            Text(Self.tokens(group.median)).monospacedDigit().foregroundStyle(.secondary)
            Text(Self.acceptance(group)).monospacedDigit()
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }

    static func profileTitle(_ profile: String) -> String {
        switch profile {
        case "slim": String(localized: "Worker-Profil", bundle: .main)
        case "global": String(localized: "Globalregeln", bundle: .main)
        default: "–"
        }
    }

    static func tokens(_ usage: TokenUsage?) -> String {
        guard let usage else { return "–" }
        return [usage.input, usage.cachedInput, usage.cacheWrite, usage.output].map(TokenUsage.format)
            .joined(separator: " · ")
    }

    static func acceptance(_ group: DelegationCostGroup) -> String {
        let merged = String(localized: "übernommen \(group.merged)", bundle: .main)
        guard group.acceptanceRate != nil else { return String(localized: "Abnahme –", bundle: .main) + " · " + merged }
        return String(localized: "Abnahme \(group.accepted)/\(group.decided)", bundle: .main) + " · " + merged
    }
}
