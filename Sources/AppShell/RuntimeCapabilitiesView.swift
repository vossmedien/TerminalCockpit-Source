import CockpitInboxFeature
import CodexAPI
import CoreDomain
import DesignSystem
import SwiftUI

/// Optional account metadata. This view does not change selection, permissions or session state.
struct RuntimeCapabilitiesView: View {
    let accountID: AccountID
    var readCapabilities: RuntimeCapabilitiesController.Reader?
    @State private var controller = RuntimeCapabilitiesController()
    @State private var isExpanded = false
    @State private var refreshRevision = 0

    private struct ReadSelection: Equatable {
        let accountID: AccountID
        let expanded: Bool
        let canRead: Bool
        let revision: Int
    }

    var body: some View {
        DisclosureGroup(
            String(localized: "Laufzeitfähigkeiten", bundle: .main), isExpanded: $isExpanded,
        ) {
            VStack(alignment: .leading, spacing: 8) {
                content
                Text(String(
                    localized: """
                    Diese Angaben beschreiben das CLI-Protokoll des gewählten Accounts. \
                    Ein laufender Prozess kann eine andere Version verwenden.
                    """,
                    bundle: .main,
                ))
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }.padding(.top, 6)
        }
        .task(id: ReadSelection(
            accountID: accountID, expanded: isExpanded, canRead: readCapabilities != nil, revision: refreshRevision,
        )) {
            await controller.load(accountID: isExpanded ? accountID : nil, reader: readCapabilities)
        }
        .accessibilityIdentifier("runtime.capabilities")
    }

    @ViewBuilder
    private var content: some View {
        switch controller.state {
        case .idle, .loading:
            ProgressView(String(localized: "Laufzeitfähigkeiten werden gelesen …", bundle: .main))
        case .unavailable:
            Text(String(localized: "Für diesen Account liegt kein lesbarer Fähigkeitsbeleg vor.", bundle: .main))
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
            refreshButton
        case let .observed(snapshot) where snapshot.accountID != accountID || readCapabilities == nil:
            ProgressView(String(localized: "Laufzeitfähigkeiten werden gelesen …", bundle: .main))
        case let .observed(snapshot):
            Text(verbatim: "\(snapshot.engineID) · \(snapshot.cliVersion ?? "–")")
                .font(.caption.weight(.semibold))
            Text(snapshot.observedAt, format: .dateTime.hour().minute().second())
                .font(.caption2).foregroundStyle(CockpitSignal.secondary)
            ForEach(SessionRuntimeOperation.allCases, id: \.self) { operation in
                capability(snapshot.capability(for: operation))
            }
            refreshButton
        }
    }

    private var refreshButton: some View {
        Button(String(localized: "Fähigkeitsbeleg neu lesen", bundle: .main)) { refreshRevision += 1 }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
    }

    private func capability(_ value: SessionRuntimeCapability) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(RuntimeCapabilitiesText.operation(value.operation)).font(.caption)
                Spacer()
                Text(RuntimeCapabilitiesText.availability(value.availability))
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            if let reason = value.reason {
                Text(RuntimeCapabilitiesText.reason(reason)).font(.caption2).foregroundStyle(CockpitSignal.secondary)
            }
        }
    }
}
