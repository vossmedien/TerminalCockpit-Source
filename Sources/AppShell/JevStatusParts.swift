import DesignSystem
import SwiftUI

/// A Jev notice in the band pattern: role mark, wrapping text (Jev's messages run long, unlike
/// `CockpitSignalBand`'s one line) and one capsule.
struct JevBanner: View {
    let text: String
    let role: CockpitSignal.Role
    var action: (() -> Void)?

    var body: some View {
        HStack(spacing: CockpitSpacing.medium) {
            CockpitSignalRoleMark(role, size: 16)
            Text(text).foregroundStyle(CockpitSignal.paper).frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(role.accessibilityLabel(for: text))
            if let action {
                Button("Einstellungen", action: action).buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
        }
        .font(.callout).padding(.horizontal, CockpitSpacing.medium).padding(.vertical, CockpitSpacing.small)
        .frame(minHeight: 44)
        // `CockpitSignalBand`'s card colour, so the raised "Einstellungen" capsule stands out.
        .background(CockpitSignal.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    role == .yourTurn ? CockpitSignal.action : CockpitSignal.stroke,
                    lineWidth: role == .yourTurn ? 2 : 1,
                )
        }
        .accessibilityElement(children: .combine)
    }
}

/// Jev's emergency stop as a capsule in `actionText` (artboard `Agenten`, "■ Jev anhalten"), not a red
/// prominent button: the view's coral stays reserved for "your turn". Stopping is immediate; only lifting
/// the stop asks first.
struct JevEmergencyButton: View {
    let jev: CockpitJev
    @State private var confirmsResume = false

    var body: some View {
        Group {
            if jev.settings.emergencyStop {
                Button("Notaus aufheben …") { confirmsResume = true }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .accessibilityIdentifier("jev.emergency.resume")
            } else {
                Button(role: .destructive) { jev.update { $0.emergencyStop = true } } label: {
                    Label("Notaus", systemImage: "stop.fill").foregroundStyle(CockpitSignal.actionText)
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .help("Stoppt sofort jede Jev-Abfrage; das heutige Verhalten gilt.")
                .accessibilityIdentifier("jev.emergency.stop")
            }
        }
        .confirmationDialog("Notaus aufheben?", isPresented: $confirmsResume) {
            Button("Notaus aufheben") { jev.update { $0.emergencyStop = false } }
        } message: {
            Text("Jev arbeitet danach wieder im gewählten Zustand.")
        }
    }
}

/// One budget figure of today: the value, its limit and how much of it is used.
struct JevMetricTile: View {
    let title: String
    let value: String
    let limit: String
    let used: Double
    let maximum: Double

    private var fraction: Double {
        maximum > 0 ? min(max(used / maximum, 0), 1) : 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.callout).foregroundStyle(CockpitSignal.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(.cockpitSignal(.title2)).foregroundStyle(CockpitSignal.paper).monospacedDigit()
                Text(limit).foregroundStyle(CockpitSignal.secondary).monospacedDigit()
            }
            HStack(spacing: 8) {
                ProgressView(value: fraction).tint(fraction >= 0.8 ? CockpitSignal.workingText : CockpitSignal.info)
                Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                    .font(.caption.monospacedDigit()).foregroundStyle(CockpitSignal.secondary)
            }
        }
        .jevTile()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(title): \(value) \(limit)"))
    }

    static func cents(_ value: Double) -> String {
        value.formatted(.currency(code: "USD").precision(.fractionLength(2)))
    }
}

extension View {
    func jevTile() -> some View {
        padding(14).frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
            .background(CockpitSignal.surfaceRaised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// The flow and the two working states, only on request.
struct JevExplanation: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("So arbeitet Jev").font(.headline)
            Text("Situation → Jev-Urteil → Freigaben und Schwellen prüfen → Aktion oder Vergleich")
                .font(.callout.weight(.medium))
            Text("**Beobachten:** Jev urteilt nur. Später zeigt der Vergleich, ob das Urteil gestimmt hätte.")
            Text(
                """
                **Steuern:** Freigegebene Aktionen wirken, wenn die Konfidenzschwelle erreicht ist. \
                Alles andere bleibt Beobachtung.
                """,
            )
            Text("**Notaus:** stoppt sofort jede Abfrage. Das heutige Verhalten gilt.")
            Text(
                """
                Nur freigegebene Projekte senden gekürzte Situationen ohne erkannte Geheimnisse an OpenRouter. \
                Schattenurteile kosten ebenfalls.
                """,
            )
            .foregroundStyle(CockpitSignal.secondary)
        }
        .font(.callout).padding(16).frame(width: 380, alignment: .leading)
    }
}
