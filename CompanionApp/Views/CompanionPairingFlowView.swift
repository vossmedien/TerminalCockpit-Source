import CompanionSecurity
import SwiftUI

/// TCPPAIR2 pairing sheet (ADR 0036, design docs/design/2026-10-05-pairing-tcppair2): find the Mac,
/// compare one code, confirm. Nothing to paste; the messages travel through CloudKit.
struct CompanionPairingFlowView: View {
    let presentation: CompanionPairingPresentation
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsReset = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer(minLength: 12)
                content
                if presentation.sawForeignMessage, !presentation.isAdopted, !presentation.hasFailed {
                    Label("Eine fremde Kopplungsnachricht wurde ignoriert.", systemImage: "exclamationmark.shield")
                        .font(.footnote).foregroundStyle(Theme.paper)
                }
                Spacer()
                buttons
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .background(AppBackground())
            .navigationTitle("Mit Mac koppeln").navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(!presentation.canCloseWithoutCancel && !presentation.hasFailed)
            .task { await presentation.poll() }
            .confirmationDialog(
                "Lokale iPhone-Kopplung zurücksetzen?", isPresented: $confirmsReset, titleVisibility: .visible,
            ) {
                Button("Kopplung auf diesem iPhone zurücksetzen", role: .destructive) {
                    do {
                        try CompanionSecureEnvironment.resetPairing()
                        dismiss()
                    } catch {
                        presentation.reportResetFailure(error)
                    }
                }
            } message: {
                Text(
                    "Entfernt nur den lokalen Sicherheitszustand dieses iPhones. Der Mac bleibt unverändert; danach neu koppeln.",
                )
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if presentation.isAdopted {
            status("Verbindung hergestellt", symbol: "checkmark.circle.fill", tint: Theme.done)
        } else if let error = presentation.error {
            VStack(spacing: 10) {
                status(error, symbol: "exclamationmark.triangle.fill", tint: Theme.workingText)
                if let detail = presentation.errorDetail {
                    Text(verbatim: detail)
                        .font(.caption2).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).textSelection(.enabled)
                }
            }
        } else if let pending = presentation.state.pending {
            VStack(spacing: 16) {
                Text("Stimmt der Code mit dem Mac überein?").foregroundStyle(.secondary)
                Text(Self.grouped(pending.verificationCode))
                    .font(.system(size: 40, weight: .semibold, design: .monospaced))
                    .padding(.vertical, 16).frame(maxWidth: .infinity)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityLabel(pending.verificationCode)
                    .accessibilityIdentifier("pairing.verification.code")
                if presentation.state.localConfirmed, !presentation.state.peerConfirmed {
                    Label("Auf dem iPhone bestätigt – warte auf den Mac …", systemImage: "checkmark")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                remainingTime
            }
        } else {
            VStack(spacing: 16) {
                ProgressView().controlSize(.large)
                Text("Suche Mac …").font(.headline)
                Text("Starte am Mac Einstellungen › iPhone-Companion › iPhone koppeln …")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                remainingTime
            }
        }
    }

    private var buttons: some View {
        VStack(spacing: 10) {
            if presentation.state.pending != nil, !presentation.state.localConfirmed, !presentation.hasFailed,
               !presentation.isAdopted {
                Button {
                    Task { await presentation.confirmDisplayedCode() }
                } label: {
                    Text("Code stimmt überein").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).tint(Theme.action).controlSize(.large)
                .disabled(presentation.isBusy)
            }
            Button {
                Task {
                    if await presentation.cancel() || presentation.hasFailed {
                        dismiss()
                    }
                }
            } label: {
                Text(presentation.canCloseWithoutCancel || presentation.hasFailed ? "Fertig" : "Abbrechen")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered).controlSize(.large)
            .disabled(presentation.isBusy)
            if presentation.hasFailed {
                Button("Lokale Kopplung zurücksetzen", role: .destructive) {
                    confirmsReset = true
                }
                .font(.footnote)
            }
        }
    }

    @ViewBuilder
    private var remainingTime: some View {
        if presentation.state.deadline != nil {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let seconds = presentation.remainingSeconds(at: context.date) ?? 0
                Text("Noch \(seconds / 60):\(String(format: "%02d", seconds % 60))")
                    .monospacedDigit().font(.footnote).foregroundStyle(seconds < 30 ? .red : .secondary)
            }
        }
    }

    private func status(_ text: String, symbol: String, tint: Color) -> some View {
        VStack(spacing: 16) {
            Image(systemName: symbol).font(.system(size: 56)).foregroundStyle(tint)
            Text(text).font(.headline).multilineTextAlignment(.center)
        }
    }

    /// "972276" reads as "972 276".
    static func grouped(_ code: String) -> String {
        code.count == 6 ? "\(code.prefix(3)) \(code.suffix(3))" : code
    }
}
