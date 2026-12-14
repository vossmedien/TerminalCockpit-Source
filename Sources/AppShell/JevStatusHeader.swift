import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// The top of the Jev page: what Jev does, the one state switch, the emergency stop, today's budget and
/// every problem that needs a look. Stopping is immediate; only lifting the stop asks first.
struct JevStatusHeader: View {
    let jev: CockpitJev
    let agreement: JevAgreement
    let openSettings: () -> Void
    var compact = false
    @State private var showsInfo = false

    private var settings: DecisionSettings {
        jev.settings
    }

    var body: some View {
        if compact {
            // Inside the decisions sheet, which is the surface: no second card (artboard `Agenten`).
            VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
                compactControls
                banners
            }
        } else {
            VStack(alignment: .leading, spacing: 16) {
                fullControls
                banners
                metrics
            }
            .padding(20)
            .background(CockpitSignal.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(CockpitSignalOutline(radius: 16))
        }
    }

    private var fullControls: some View {
        HStack(alignment: .center, spacing: 16) {
            Image(systemName: symbol).font(.title)
                .foregroundStyle(settings.emergencyStop ? CockpitSignal.actionText : CockpitSignal.paper)
                .frame(width: 36)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(JevPageModel.headline(settings)).font(.cockpitSignal(.title2))
                        .foregroundStyle(CockpitSignal.paper)
                    Button { showsInfo = true } label: { Image(systemName: "info.circle") }
                        .buttonStyle(CockpitIconButtonStyle()).help("So arbeitet Jev")
                        .accessibilityLabel("So arbeitet Jev")
                        .cockpitPopover(isPresented: $showsInfo, arrowEdge: .bottom) { JevExplanation() }
                }
                Text(JevPageModel.permissionSummary(settings)).font(.callout)
                    .foregroundStyle(CockpitSignal.secondary)
            }
            Spacer(minLength: 12)
            JevRunStatePicker(jev: jev).disabled(settings.emergencyStop)
            permissionsButton
            JevEmergencyButton(jev: jev)
        }
    }

    /// The sheet's header row carries permissions and the stop; here only state and switch.
    private var compactControls: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
            HStack(spacing: CockpitSpacing.small) {
                Text(JevPageModel.headline(settings)).font(.callout.weight(.semibold))
                    .foregroundStyle(CockpitSignal.paper).lineLimit(2)
                Spacer(minLength: CockpitSpacing.small)
                JevRunStatePicker(jev: jev).disabled(settings.emergencyStop)
            }
            Text(JevPageModel.permissionSummary(settings)).font(.caption).foregroundStyle(CockpitSignal.secondary)
        }
    }

    private var metrics: some View {
        HStack(spacing: 12) {
            JevMetricTile(
                title: "Abfragen heute", value: "\(jev.callsToday)", limit: "/ \(settings.effectiveCallLimit)",
                used: Double(jev.callsToday), maximum: Double(settings.effectiveCallLimit),
            )
            JevMetricTile(
                title: "Kosten heute", value: JevMetricTile.cents(jev.costToday),
                limit: "/ " + JevMetricTile.cents(settings.effectiveSpendLimitUSD),
                used: jev.costToday, maximum: settings.effectiveSpendLimitUSD,
            )
            JevAgreementTile(agreement: agreement)
        }
    }

    private var symbol: String {
        if settings.emergencyStop {
            return "stop.circle.fill"
        }
        return switch JevRunState(settings) {
        case .off: "pause.circle"
        case .observing: "eye"
        case .steering: "hand.point.up.left"
        }
    }

    private var permissionsButton: some View {
        Button("Freigaben bearbeiten …", action: openSettings)
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
    }

    @ViewBuilder
    private var banners: some View {
        if settings.emergencyStop {
            JevBanner(text: "Notaus ist aktiv. Jev fragt nichts ab, das heutige Verhalten gilt.", role: .error)
        }
        if let failure = jev.failure {
            JevBanner(
                text: "Jev antwortet nicht: \(failure). Das heutige Verhalten gilt.", role: .error,
                action: jev.keyRejected || jev.hasKey == false ? openSettings : nil,
            )
        } else if jev.hasKey == false {
            JevBanner(text: "Kein OpenRouter-Schlüssel im Schlüsselbund.", role: .yourTurn, action: openSettings)
        } else if !jev.isAvailable {
            JevBanner(text: "Jev-Verbindung ist noch nicht verfügbar.", role: .working, action: openSettings)
        }
        if !settings.emergencyStop, JevRunState(settings) == .steering, settings.liveSites.isEmpty {
            JevBanner(
                text: "Im Steuermodus ist noch keine Aktion freigegeben; alle Urteile bleiben Schattenurteile.",
                role: .info, action: openSettings,
            )
        }
    }
}

/// Off, observing or steering. Never changes which projects or actions are permitted; steering with
/// permitted actions arms them, so that one step asks first.
struct JevRunStatePicker: View {
    let jev: CockpitJev
    @State private var confirmsSteering = false

    var body: some View {
        Picker("Jev-Zustand", selection: Binding(
            get: { JevRunState(jev.settings) },
            set: { state in
                if state == .steering, !jev.settings.liveSites.isEmpty {
                    confirmsSteering = true
                } else {
                    jev.update { state.apply(to: &$0) }
                }
            },
        )) {
            ForEach(JevRunState.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
        .accessibilityIdentifier("jev.mode")
        .confirmationDialog("Steuern einschalten?", isPresented: $confirmsSteering) {
            Button("Steuern einschalten") { jev.update { JevRunState.steering.apply(to: &$0) } }
        } message: {
            Text(JevPageModel.armingSummary(jev.settings))
        }
    }
}
