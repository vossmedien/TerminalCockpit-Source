import CoreDomain
import DesignSystem
import SwiftUI

/// Shows native agent mode (`Teamwork`, `Plan`, `Goal`) and wave execution mode / allowlist on tiles.
struct SessionWaveBadge: View {
    let sessionID: SessionID
    var providerTitle: String?
    var statusTitle: String?

    var body: some View {
        let link = CockpitWorkerLinks.shared.links[sessionID]
        let mode = CockpitSessionAgentModes.shared.effectiveMode(for: sessionID, link: link)
        // #353: a wave shows how many board tickets it carries, from the lead's ticket book.
        let tickets = link.map { CockpitBoardLeadBindings.shared.book.tickets(of: $0.delegationID).map(\.number) }
        let badges = Self.describeBadges(
            mode: mode, contract: link?.contract, tickets: tickets ?? [], providerTitle: providerTitle,
            statusTitle: statusTitle,
        )
        ForEach(badges, id: \.label) { badge in
            CockpitStatusBadge(title: badge.label, systemImage: badge.symbol, color: badge.color)
                .fixedSize(horizontal: true, vertical: false)
                .help(badge.help)
        }
    }

    struct Description: Equatable {
        let label: String
        let symbol: String
        let color: Color
        let help: String

        init(label: String, symbol: String, color: Color = CockpitSignal.info, help: String) {
            self.label = label
            self.symbol = symbol
            self.color = color
            self.help = help
        }
    }

    static func describeBadges(
        mode: NativeAgentMode, contract: DelegationContract?, tickets: [Int] = [],
        providerTitle: String? = nil, statusTitle: String? = nil,
    ) -> [Description] {
        [
            describeMode(mode, providerTitle: providerTitle, statusTitle: statusTitle),
            contract.flatMap { describe($0, tickets: tickets) },
        ].compactMap(\.self)
    }

    static func describeMode(
        _ mode: NativeAgentMode, providerTitle: String? = nil, statusTitle: String? = nil,
    ) -> Description? {
        guard mode != .standard else { return nil }
        let details = [
            "Modus: \(mode.title)",
            providerTitle.map { "Anbieter: \($0)" },
            statusTitle.map { "Status: \($0)" },
        ].compactMap(\.self).joined(separator: " · ")
        switch mode {
        case .standard:
            return nil
        case .teamwork:
            return Description(label: "Teamwork", symbol: "person.3.fill", color: CockpitSignal.info, help: details)
        case .plan:
            return Description(
                label: "Plan", symbol: "list.bullet.clipboard", color: CockpitSignal.review, help: details,
            )
        case .goal:
            return Description(label: "Goal", symbol: "target", color: CockpitSignal.doneText, help: details)
        }
    }

    /// `tickets`: the wave's board tickets; a wave of several shows their count, a single ticket does not.
    static func describe(_ contract: DelegationContract, tickets: [Int] = []) -> Description? {
        let mode = contract.executionMode ?? .single
        let files = contract.ownedFiles
        if mode == .swarmWave {
            var details = ["Modus A (Swarm-Welle)"]
            if tickets.count > 1 {
                details.append("\(tickets.count) Tickets: " + tickets.map { "#\($0)" }.joined(separator: ", "))
            }
            if !files.isEmpty {
                details.append("Allowlist: \(files.count) Pfade")
            }
            return Description(
                label: tickets.count > 1 ? "Welle · A · \(tickets.count) Tickets" : "Welle · A",
                symbol: "square.stack.3d.up", color: CockpitSignal.info, help: details.joined(separator: " · "),
            )
        }
        guard !files.isEmpty else { return nil }
        let preview = files.prefix(4).joined(separator: ", ") + (files.count > 4 ? ", …" : "")
        return Description(
            label: "Allowlist \(files.count)",
            symbol: "lock.doc",
            color: CockpitSignal.info,
            help: "Modus B · Dateigrenze (\(files.count)): \(preview)",
        )
    }
}
