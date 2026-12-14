import CockpitInboxFeature
import CompanionSecurity
import DesignSystem
import SwiftUI

/// TCPPAIR2 pairing sheet (ADR 0036, design docs/design/2026-10-05-pairing-tcppair2): wait for the
/// iPhone, compare one code, confirm. No text to copy; the messages travel through CloudKit.
struct CompanionMacPairingView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var controller: CompanionMacPairingController

    init(companion: CockpitCompanion) {
        _controller = State(initialValue: CompanionMacPairingController(companion: companion))
    }

    var body: some View {
        VStack(spacing: 20) {
            Text(String(localized: "iPhone koppeln", bundle: .main)).font(.cockpitSignal(.title2))
            ScrollView {
                content.frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            if controller.sawForeignMessage, controller.stage == .waitingForPhone || controller.stage == .comparing {
                Label(
                    String(localized: "Eine fremde Kopplungsnachricht wurde ignoriert.", bundle: .main),
                    systemImage: "exclamationmark.shield",
                )
                .font(.caption).foregroundStyle(CockpitSignal.workingText)
            }
            buttons
        }
        .padding(24)
        .cockpitResizableSheet(minWidth: 440, idealWidth: 580, minHeight: 320, idealHeight: 420)
        .interactiveDismissDisabled(controller.isBusy)
        .task { await controller.begin() }
        .onDisappear { Task { await controller.close() } }
    }

    @ViewBuilder
    private var content: some View {
        switch controller.stage {
        case .idle:
            ProgressView().controlSize(.large)
        case .waitingForPhone:
            VStack(spacing: 12) {
                ProgressView().controlSize(.large)
                Text(String(localized: "Warte auf iPhone …", bundle: .main)).font(.headline)
                Text(String(localized: "Öffne am iPhone Cockpit › Einstellungen › Mit Mac koppeln", bundle: .main))
                    .foregroundStyle(CockpitSignal.secondary).multilineTextAlignment(.center)
                remainingTime
            }
        case .comparing:
            VStack(spacing: 12) {
                Text(String(localized: "Stimmt der Code mit dem iPhone überein?", bundle: .main)).font(.headline)
                if let code = controller.code {
                    Text(Self.grouped(code)).font(.system(size: 40, weight: .semibold, design: .monospaced))
                        .accessibilityLabel(code).accessibilityIdentifier("companion.pairing.code")
                }
                Text(String(
                    localized: "Ein iPhone hat geantwortet. Zeigt dein iPhone keinen Code, brich hier ab.",
                    bundle: .main,
                ))
                .font(.caption).foregroundStyle(CockpitSignal.secondary).multilineTextAlignment(.center)
                if controller.isWaitingForPhoneConfirmation {
                    Label(
                        String(localized: "Auf dem Mac bestätigt – warte auf das iPhone …", bundle: .main),
                        systemImage: "checkmark",
                    )
                    .foregroundStyle(CockpitSignal.secondary)
                }
                remainingTime
            }
        case .paired:
            status(
                String(localized: "iPhone gekoppelt", bundle: .main),
                symbol: "checkmark.circle.fill",
                tint: CockpitSignal.doneText,
            )
        case .expired:
            status(
                String(localized: "Zeit abgelaufen – erneut versuchen", bundle: .main),
                symbol: "exclamationmark.triangle.fill", tint: CockpitSignal.actionText,
            )
        case .rejected:
            status(
                String(localized: "Codes stimmen nicht überein – Kopplung abgebrochen", bundle: .main),
                symbol: "exclamationmark.triangle.fill", tint: CockpitSignal.actionText,
            )
        case let .paused(until):
            status(
                String(
                    localized: "Zu viele Versuche – erneut ab \(until.formatted(date: .omitted, time: .shortened))",
                    bundle: .main,
                ),
                symbol: "exclamationmark.triangle.fill", tint: CockpitSignal.actionText,
            )
        case .failed:
            VStack(spacing: 8) {
                status(
                    String(localized: "Kopplung nicht möglich. Trenne eine bestehende Kopplung zuerst.", bundle: .main),
                    symbol: "exclamationmark.triangle.fill", tint: CockpitSignal.actionText,
                )
                if let detail = controller.failureDetail {
                    Text(verbatim: detail)
                        .font(.caption2)
                        .foregroundStyle(CockpitSignal.secondary)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder
    private var buttons: some View {
        switch controller.stage {
        case .comparing:
            VStack(spacing: 8) {
                Button(String(localized: "Code stimmt überein", bundle: .main)) {
                    Task { await controller.confirmCode() }
                }
                .buttonStyle(CockpitSignalActionButtonStyle()).disabled(!controller.canConfirm)
                Button(String(localized: "Codes stimmen nicht", bundle: .main)) {
                    Task { await controller.rejectCode() }
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                Button(String(localized: "Abbrechen", bundle: .main)) {
                    Task { await controller.close(); dismiss() }
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle()).keyboardShortcut(.cancelAction)
            }
        case .paired, .expired, .rejected, .paused, .failed:
            Button(String(localized: "Fertig", bundle: .main)) {
                Task { await controller.close(); dismiss() }
            }
            .buttonStyle(CockpitSignalActionButtonStyle()).keyboardShortcut(.defaultAction)
        case .idle, .waitingForPhone:
            Button(String(localized: "Abbrechen", bundle: .main)) {
                Task { await controller.close(); dismiss() }
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle()).keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder
    private var remainingTime: some View {
        if let seconds = controller.remainingSeconds {
            Text(String(localized: "Noch \(seconds / 60):\(String(format: "%02d", seconds % 60))", bundle: .main))
                .monospacedDigit().foregroundStyle(seconds < 30 ? CockpitSignal.actionText : CockpitSignal.secondary)
        }
    }

    private func status(_ text: String, symbol: String, tint: Color) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 44)).foregroundStyle(tint)
            Text(text).font(.headline).multilineTextAlignment(.center)
        }
    }

    /// "972276" reads as "972 276".
    static func grouped(_ code: String) -> String {
        code.count == 6 ? "\(code.prefix(3)) \(code.suffix(3))" : code
    }
}
