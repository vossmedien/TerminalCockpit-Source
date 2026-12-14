import CockpitInboxFeature
import CoreDomain
import SwiftUI

/// The acceptance budget of the running orders (SPAR-AC-7): accepted of decided, open parts, the
/// correction rounds and the measured review cost. Read from the existing receipts; without a
/// measurement the line says so instead of showing an invented saving (D5). The receipts are files:
/// the loader reads them detached and the body only shows what arrived (review W6). The inbox is not
/// part of the view, so the body cannot read the receipts at all.
struct OrchestrationAcceptanceSection: View {
    /// Reads the ledger, by default off the main thread. A test replaces it and counts the calls: a
    /// body that read the receipts itself would run the counter while it is built.
    var load: @Sendable () async -> AcceptanceLedger = {
        await Task.detached(priority: .utility) { DelegationInbox.standard.acceptanceLedger() }.value
    }

    @State private var ledger: AcceptanceLedger?

    var body: some View {
        Section(String(localized: "Abnahme und Review-Kosten", bundle: .main)) {
            if let ledger {
                values(ledger)
            } else {
                Text(String(localized: "Wird geladen …", bundle: .main))
                    .foregroundStyle(.secondary)
            }
            Text(String(
                localized: """
                Jeder Teilauftrag endet mit genau einer Lead-Entscheidung; nach zwei Korrekturrunden wird \
                angenommen, zurückgezogen oder kleiner geschnitten. Ein Gespart-Wert erscheint erst mit \
                einer gemessenen Vergleichsbasis.
                """, bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .task {
            guard ledger == nil else { return }
            ledger = await load()
        }
    }

    @ViewBuilder
    private func values(_ ledger: AcceptanceLedger) -> some View {
        LabeledContent(String(localized: "Abnahme", bundle: .main)) {
            Text("\(ledger.accepted)/\(ledger.decided)")
                .textSelection(.enabled)
                .accessibilityIdentifier("orchestration.acceptance.count")
        }
        LabeledContent(String(localized: "Korrekturrunden", bundle: .main)) {
            Text("\(min(ledger.correctionRounds, AcceptanceBudget.maximumCorrectionRounds))"
                + "/\(AcceptanceBudget.maximumCorrectionRounds)")
        }
        LabeledContent(String(localized: "Review-Kosten je Delegation", bundle: .main)) {
            Text(ledger.reviewCostText)
                .accessibilityIdentifier("orchestration.acceptance.reviewCost")
        }
        if ledger.open > 0 {
            LabeledContent(String(localized: "Offene Teile", bundle: .main)) { Text("\(ledger.open)") }
        }
    }
}
