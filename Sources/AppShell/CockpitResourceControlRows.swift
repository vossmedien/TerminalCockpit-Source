import DesignSystem
import Foundation
import SwiftUI

struct CockpitResourceControlRow: Identifiable {
    let id: String
    let title: String
    let state: CockpitResourceState?
    let restingTitle: String?
    var resume: (() -> Void)?
    var sleep: (() -> Void)?
    var cancel: (() -> Void)?
    var reconcile: (() -> Void)?
}

struct CockpitResourceControlRowView: View {
    let row: CockpitResourceControlRow

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let state = row.state {
                Label(state.title, systemImage: state.symbol)
                    .foregroundStyle(state.kind == .unknown ? CockpitSignal.workingText : CockpitSignal.secondary)
                Text(state.detail).foregroundStyle(CockpitSignal.secondary)
                if let since = state.since {
                    Text(since, format: .dateTime.day().month().hour().minute().second()).foregroundStyle(.secondary)
                }
            } else if let title = row.restingTitle {
                Text(title).foregroundStyle(.secondary)
            }
            HStack {
                if let resume = row.resume {
                    Button(
                        String(localized: "Gezielt fortsetzen", bundle: .main),
                        action: resume,
                    )
                }
                if let sleep = row.sleep {
                    Button(String(localized: "Sicher schlafen", bundle: .main), action: sleep)
                }
                if let cancel = row.cancel {
                    Button(
                        String(localized: "Warteauftrag abbrechen", bundle: .main),
                        action: cancel,
                    )
                }
                if let reconcile = row.reconcile {
                    Button(
                        String(localized: "Originalzustand prüfen", bundle: .main),
                        action: reconcile,
                    )
                }
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
        }
        .font(.caption)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("resource.control." + row.id)
    }
}
