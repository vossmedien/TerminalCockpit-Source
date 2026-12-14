import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// The confirmation before a manual start or resume. The report is already local; this view only
/// shows it and returns one decision. It has no repair button and no automatic continuation.
struct StartPreflightSheet: View {
    let onStart: @MainActor () -> Void
    let onCancel: @MainActor () -> Void
    @State private var model: StartPreflightModel

    init(
        input: StartPreflightInput,
        onStart: @escaping @MainActor () -> Void,
        onCancel: @escaping @MainActor () -> Void,
    ) {
        _model = State(initialValue: StartPreflightModel(input: input))
        self.onStart = onStart
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.large) {
            HStack(alignment: .firstTextBaseline, spacing: CockpitSpacing.small) {
                Image(systemName: "checklist")
                    .foregroundStyle(CockpitSignal.secondary)
                Text(String(localized: "Startklarheit", bundle: .main))
                    .font(.cockpitSignal(.title2))
                    .foregroundStyle(CockpitSignal.paper)
                Spacer()
                if case let .ready(report) = model.phase {
                    statusBadge(report)
                }
            }
            Text(
                String(
                    localized: "\(model.input.sessionName) startet gleich. Prüfe vorher den lokalen Stand.",
                    bundle: .main,
                ),
            )
            .font(.callout)
            .foregroundStyle(CockpitSignal.secondary)

            ScrollView {
                switch model.phase {
                case .loading:
                    HStack(spacing: CockpitSpacing.small) {
                        ProgressView().controlSize(.small)
                        Text(String(localized: "Prüfe Arbeitsstand …", bundle: .main))
                            .foregroundStyle(CockpitSignal.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, CockpitSpacing.medium)
                case let .ready(report):
                    StartPreflightReportView(report: report)
                }
            }
            .scrollBounceBehavior(.basedOnSize)

            Divider()
            HStack(alignment: .center, spacing: CockpitSpacing.small) {
                Text(
                    String(
                        localized: "Nur eine Anzeige: nichts wird geändert, repariert oder hochgeladen.",
                        bundle: .main,
                    ),
                )
                .font(.caption)
                .foregroundStyle(CockpitSignal.secondary)
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main)) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                Button(startTitle) { onStart() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(CockpitSignalActionButtonStyle())
                    .disabled(isLoading)
            }
        }
        .padding(CockpitSpacing.xxLarge)
        .cockpitResizableSheet(minWidth: 480, idealWidth: 700, minHeight: 360, idealHeight: 520)
        .task { await model.load() }
    }

    private var isLoading: Bool {
        if case .loading = model.phase {
            true
        } else {
            false
        }
    }

    private var startTitle: String {
        guard case let .ready(report) = model.phase else {
            return String(localized: "Starten", bundle: .main)
        }
        return report.requiresAcknowledgement
            ? String(localized: "Trotzdem starten", bundle: .main)
            : String(localized: "Starten", bundle: .main)
    }

    private func statusBadge(_ report: StartPreflightReport) -> some View {
        if report.requiresAcknowledgement {
            CockpitSignalBadge(
                String(localized: "Konflikt", bundle: .main), systemImage: "exclamationmark.octagon", role: .error,
            )
        } else if report.hasWarnings {
            CockpitSignalBadge(String(localized: "Hinweise", bundle: .main), systemImage: "info.circle", role: .info)
        } else {
            CockpitSignalBadge(String(localized: "Bereit", bundle: .main), systemImage: "checkmark.circle", role: .done)
        }
    }
}
