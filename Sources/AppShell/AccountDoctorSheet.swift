import CockpitInboxFeature
import CodexAPI
import DesignSystem
import Foundation
import SwiftUI

struct AccountDoctorSheet: View {
    @Bindable var controller: AccountManagementController
    var readCapabilities: RuntimeCapabilitiesController.Reader?

    var body: some View {
        Group {
            if let systemCheck = controller.activeSystemCheck {
                VStack(spacing: 0) {
                    header(systemCheck)
                    Divider()
                    stateContent(systemCheck)
                    if let readCapabilities {
                        Divider()
                        RuntimeCapabilitiesView(
                            accountID: systemCheck.accountID,
                            readCapabilities: readCapabilities,
                        )
                        .id(systemCheck.accountID)
                        .padding(20)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .cockpitResizableSheet(minWidth: 500, idealWidth: 680, minHeight: 420, idealHeight: 620)
        .onExitCommand { controller.dismissSystemCheck() }
    }
}

private extension AccountDoctorSheet {
    func header(_ systemCheck: ActiveAccountSystemCheck) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Codex-Systemcheck", bundle: .main))
                    .font(.cockpitSignal(.title2))
                Text(systemCheck.alias)
                    .foregroundStyle(CockpitSignal.secondary)
            }
            Spacer()
            Button(closeButtonTitle(systemCheck.state)) {
                controller.dismissSystemCheck()
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .keyboardShortcut(.cancelAction)
            .accessibilityHint(String(
                localized: "Schließt den Systemcheck und beendet einen laufenden Prüfvorgang.",
                bundle: .main,
            ))
        }
        .padding(20)
    }

    @ViewBuilder
    func stateContent(_ systemCheck: ActiveAccountSystemCheck) -> some View {
        switch systemCheck.state {
        case .readyToStart:
            readiness(systemCheck)
        case .running:
            running(systemCheck)
        case let .failed(message):
            failure(systemCheck, message: message)
        case let .ready(report):
            reportContent(systemCheck, report: report)
        }
    }

    func running(_ systemCheck: ActiveAccountSystemCheck) -> some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
                .controlSize(.large)
            Text(String(localized: "Systemcheck für \(systemCheck.alias) läuft …", bundle: .main))
                .font(.headline)
            Text(String(
                localized: "Dies kann durch Netzwerk- und Systemprüfungen bis zu zwei Minuten dauern.",
                bundle: .main,
            ))
            .foregroundStyle(CockpitSignal.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(localized: "Codex-Systemcheck für \(systemCheck.alias) läuft", bundle: .main))
    }

    func failure(_ systemCheck: ActiveAccountSystemCheck, message: String) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(CockpitSignal.actionText)
                    .accessibilityHidden(true)
                Text(String(localized: "Systemcheck nicht verfügbar", bundle: .main))
                    .font(.title3.bold())
                Text(message)
                    .foregroundStyle(CockpitSignal.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                Button(String(localized: "Erneut versuchen", bundle: .main), systemImage: "arrow.clockwise") {
                    controller.startSystemCheck()
                }
                .buttonStyle(CockpitSignalActionButtonStyle())
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(
            localized: "Systemcheck für \(systemCheck.alias) fehlgeschlagen: \(message)",
            bundle: .main,
        ))
    }

    func reportContent(
        _ systemCheck: ActiveAccountSystemCheck,
        report: CodexDoctorReport,
    ) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                reportSummary(systemCheck, report: report)
                ForEach(report.checks) { check in
                    checkRow(check)
                }
            }
            .padding(20)
        }
    }

    func reportSummary(
        _ systemCheck: ActiveAccountSystemCheck,
        report: CodexDoctorReport,
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label(report.overallStatus.doctorTitle, systemImage: report.overallStatus.doctorSymbol)
                    .font(.headline)
                    .foregroundStyle(report.overallStatus.doctorColor)
                Spacer()
                Text("Codex \(report.codexVersion)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(CockpitSignal.secondary)
            }
            Text(countSummary(report))
                .foregroundStyle(CockpitSignal.secondary)
            HStack {
                Text(String(localized: "Nur redigierte Zusammenfassungen werden angezeigt.", bundle: .main))
                    .font(.caption)
                    .foregroundStyle(CockpitSignal.secondary)
                Spacer()
                Button(String(localized: "Erneut prüfen", bundle: .main), systemImage: "arrow.clockwise") {
                    controller.startSystemCheck()
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
        }
        .padding(16)
        .cockpitSignalSurface(radius: CockpitRadius.panel)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(
            localized: "Systemcheck für \(systemCheck.alias): \(report.overallStatus.doctorTitle)",
            bundle: .main,
        ))
        .accessibilityValue(countSummary(report))
    }

    func checkRow(_ check: CodexDoctorCheck) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: check.status.doctorSymbol)
                    .foregroundStyle(check.status.doctorColor)
                    .accessibilityHidden(true)
                Text(check.category)
                    .font(.headline)
                Spacer()
                Text("\(check.durationMilliseconds) ms")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(CockpitSignal.secondary)
            }
            Text(check.summary)
                .fixedSize(horizontal: false, vertical: true)
            if let remediation = check.remediation {
                VStack(alignment: .leading, spacing: 3) {
                    Text(String(localized: "Empfehlung", bundle: .main))
                        .font(.caption.bold())
                        .foregroundStyle(CockpitSignal.secondary)
                    Text(remediation)
                        .font(.callout)
                        .foregroundStyle(CockpitSignal.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .cockpitSignalSurface(radius: CockpitSignal.rowRadius)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(check.status.doctorTitle), \(check.category)")
        .accessibilityValue(accessibilityValue(for: check))
        .accessibilityHint(check.remediation == nil
            ? String(localized: "Keine Empfehlung", bundle: .main)
            : String(localized: "Die angezeigte Empfehlung wird nicht automatisch ausgeführt.", bundle: .main))
    }

    func closeButtonTitle(_ state: ActiveAccountSystemCheck.State) -> String {
        switch state {
        case .running: String(localized: "Abbrechen", bundle: .main)
        case .failed, .ready, .readyToStart: String(localized: "Fertig", bundle: .main)
        }
    }

    func countSummary(_ report: CodexDoctorReport) -> String {
        let failures = report.checks.count(where: { $0.status == .fail })
        let warnings = report.checks.count(where: { $0.status == .warning })
        let successful = report.checks.count(where: { $0.status == .ok })
        let unknown = report.checks.count(where: { $0.status == .unknown })
        return String(
            localized:
            "\(failures) Fehler · \(warnings) Warnungen · \(successful) in Ordnung · \(unknown) unbekannt",
            bundle: .main,
        )
    }

    func accessibilityValue(for check: CodexDoctorCheck) -> String {
        guard let remediation = check.remediation else { return check.summary }
        return String(
            localized: "\(check.summary). Empfehlung: \(remediation)",
            bundle: .main,
        )
    }
}
