import DesignSystem
import Foundation
import SwiftUI
import TerminalHostProtocol

struct CockpitResourceSystemStatus: View {
    @AppStorage(CockpitInactiveSessionDeactivator.enabledKey) private var sleepsAutomatically = true
    @AppStorage(CockpitAgentProcessCeiling.key) private var agentCeiling = CockpitAgentProcessCeiling.defaultLimit

    var body: some View {
        let resources = CockpitResourceComposition.shared
        let sample = resources.hostStatus?.resources
        let fresh = !resources.hostReadFailed && sample?.isFresh(at: Date()) == true
        CockpitResourceCard {
            VStack {
                LabeledContent(String(localized: "Speicherdruck bei Messung", bundle: .main)) {
                    Text(fresh ? pressure(sample?.pressure) : String(
                        localized: "Unbekannt oder veraltet",
                        bundle: .main,
                    ))
                }
                if let sample {
                    LabeledContent(String(localized: "Stand der Hostmessung", bundle: .main)) {
                        Text(sample.capturedAt, format: .dateTime.hour().minute().second())
                        Text(sample.capturedAt, style: .relative)
                    }
                    LabeledContent(
                        String(localized: "Verfügbar", bundle: .main),
                        value: bytes(sample.availableMemoryBytes),
                    )
                    LabeledContent(
                        String(localized: "Komprimiert", bundle: .main),
                        value: bytes(sample.compressedBytes),
                    )
                    LabeledContent(String(localized: "Swap", bundle: .main), value: bytes(sample.swapUsedBytes))
                }
                agentCount
            }
            .font(.caption.monospacedDigit())
            Text(String(localized: "Hostmessung: Momentaufnahme, höchstens 5 Sekunden frisch.", bundle: .main))
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Toggle(
                String(localized: "Untätige Sessions sicher schlafen legen", bundle: .main),
                isOn: $sleepsAutomatically,
            )
            .accessibilityIdentifier("resources.auto-sleep")
            CockpitSleepQuietPeriodPicker()
                .disabled(!sleepsAutomatically)
            Stepper(
                value: $agentCeiling, in: CockpitAgentProcessCeiling.accepted, step: 2,
            ) {
                LabeledContent(String(localized: "Obergrenze laufender Agenten", bundle: .main)) {
                    Text(agentCeiling, format: .number)
                }
            }
            .accessibilityIdentifier("resources.agent-ceiling")
            Text(String(
                localized: "Darüber schlafen untätige Sessions schon nach 2 Minuten. Neue Starts laufen weiter.",
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
            Text(String(
                localized: "Bei Druck früher. Aktive Ziele, Eingaben, Fragen und Übergaben bleiben geschützt.",
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
            Text(String(
                localized: "Footprint, RSS, komprimierter Speicher und Swap sind getrennte Werte; keine Summe.",
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Running agent CLIs against the soft ceiling, orange while it is exceeded.
    private var agentCount: some View {
        // The stepper's value right away; the maintenance pass adopts it for the toolbar and the rest interval.
        let limit = CockpitAgentProcessCeiling.accepted.contains(agentCeiling) ? agentCeiling
            : CockpitAgentProcessCeiling.defaultLimit
        return LabeledContent(String(localized: "Laufende Agenten", bundle: .main)) {
            if let running = CockpitAgentProcessCeiling.shared.running {
                Text(String(localized: "\(running) von \(limit)", bundle: .main))
                    .foregroundStyle(running > limit ? CockpitSignal.workingText : .primary)
                    .fontWeight(running > limit ? .semibold : .regular)
            } else {
                Text(String(localized: "Noch nicht gezählt", bundle: .main))
            }
        }
        .accessibilityIdentifier("resources.agent-count")
    }

    private func pressure(_ value: HostMemoryPressure?) -> String {
        switch value {
        case .normal: String(localized: "Normal", bundle: .main)
        case .warning: String(localized: "Warnung", bundle: .main)
        case .critical: String(localized: "Kritisch", bundle: .main)
        case .unknown, nil: String(localized: "Unbekannt", bundle: .main)
        }
    }

    private func bytes(_ value: UInt64?) -> String {
        value.map { (Double($0) / 1_048_576).formatted(.number.precision(.fractionLength(1))) + " MiB" }
            ?? String(localized: "Unbekannt", bundle: .main)
    }
}

/// The rest interval before an idle session may sleep; the existing auto-sleep switch stays separate.
struct CockpitSleepQuietPeriodPicker: View {
    @AppStorage(CockpitSessionSleepQuietPeriod.key) private var minutes = CockpitSessionSleepQuietPeriod.defaultMinutes

    var body: some View {
        Picker(String(localized: "Ruhezeit", bundle: .main), selection: Binding(
            // A stored value outside the accepted range shows the interval that actually applies.
            get: { CockpitSessionSleepQuietPeriod.accepted.contains(minutes) ? minutes
                : CockpitSessionSleepQuietPeriod.defaultMinutes
            },
            set: { minutes = $0 },
        )) {
            ForEach(choices, id: \.self) { value in
                Text(String(localized: "\(value) Minuten", bundle: .main)).tag(value)
            }
        }
        .accessibilityIdentifier("resources.sleep-quiet-period")
    }

    /// A value set outside the picker stays selectable instead of showing an empty selection.
    private var choices: [Int] {
        let current = CockpitSessionSleepQuietPeriod.minutes()
        return Set(CockpitSessionSleepQuietPeriod.choices + [current]).sorted()
    }
}
