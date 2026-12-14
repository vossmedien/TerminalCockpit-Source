import DesignSystem
import SwiftUI

/// The read-only body of the Startklarheit sheet. Kept apart from the confirmation chrome so the
/// sheet stays small and each row can be read and tested on its own.
struct StartPreflightReportView: View {
    let report: StartPreflightReport

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            projectRow
            checkoutRow
            otherSessionsRow
            instructionsRow
            usageRow
            if !report.writerConflicts.isEmpty {
                conflictBox
            }
        }
    }

    private var projectRow: some View {
        StartPreflightRow(
            icon: "folder",
            title: String(localized: "Projekt", bundle: .main),
            value: report.path,
            detail: report.pathExists ? nil : String(
                localized: "Der Ordner ist nicht erreichbar. Ein Start wird wahrscheinlich scheitern.",
                bundle: .main,
            ),
            tone: report.pathExists ? .normal : .warning,
        )
    }

    private var checkoutRow: some View {
        StartPreflightRow(
            icon: "arrow.triangle.branch",
            title: String(localized: "Arbeitsstand", bundle: .main),
            value: checkoutValue,
            detail: checkoutDetail,
            tone: report.checkoutError == nil && report.changedFiles.isEmpty ? .normal : .warning,
        )
    }

    private var otherSessionsRow: some View {
        StartPreflightRow(
            icon: "terminal",
            title: String(localized: "Andere Sessions", bundle: .main),
            value: otherSessionsValue,
            detail: otherSessionsDetail,
            tone: report.otherRunningSessions.isEmpty ? .normal : .warning,
        )
    }

    private var instructionsRow: some View {
        StartPreflightRow(
            icon: "doc.text",
            title: String(localized: "Anweisungen", bundle: .main),
            value: instructionsValue,
            detail: instructionsDetail,
            tone: report.instructionWarnings.isEmpty ? .normal : .warning,
        )
    }

    private var usageRow: some View {
        StartPreflightRow(
            icon: "gauge.with.dots.needle.33percent",
            title: String(localized: "Konto", bundle: .main),
            value: usageTitle,
            detail: usageDetail,
            tone: report.usage.hasWarning ? .warning : .normal,
        )
    }

    private var conflictBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                String(localized: "Bewiesener Writer-Konflikt", bundle: .main),
                systemImage: "exclamationmark.octagon.fill",
            )
            .font(.callout.weight(.semibold))
            .foregroundStyle(CockpitSignal.actionText)
            ForEach(report.writerConflicts, id: \.self) { conflict in
                Text(conflict)
                    .font(.caption)
                    .foregroundStyle(CockpitSignal.secondary)
            }
            Text(String(
                localized: "Ein Start kann eine laufende Eingabe oder Wiederherstellung stören.",
                bundle: .main,
            ))
            .font(.caption)
            .foregroundStyle(CockpitSignal.secondary)
            Text(String(localized: "Fahre nur fort, wenn du den Zustand geprüft hast.", bundle: .main))
                .font(.caption)
                .foregroundStyle(CockpitSignal.secondary)
        }
        .padding(CockpitSpacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CockpitSignal.surface, in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius))
        .overlay {
            RoundedRectangle(cornerRadius: CockpitSignal.rowRadius)
                .strokeBorder(CockpitSignal.actionText, lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }

    private var checkoutValue: String {
        if report.checkoutError != nil {
            return String(localized: "Nicht lesbar", bundle: .main)
        }
        let branch = report.branch ?? String(localized: "Detached HEAD", bundle: .main)
        let changes = report.changedFiles.count
        return changes == 0
            ? String(localized: "\(branch) · sauber", bundle: .main)
            : String(localized: "\(branch) · \(changes) geänderte Datei(en)", bundle: .main)
    }

    private var checkoutDetail: String? {
        if let error = report.checkoutError {
            return error
        }
        guard !report.changedFiles.isEmpty else { return nil }
        let shown = report.changedFiles.prefix(6).joined(separator: "\n")
        let remaining = report.changedFiles.count - min(6, report.changedFiles.count)
        return remaining > 0
            ? shown + "\n" + String(localized: "… und \(remaining) weitere", bundle: .main)
            : shown
    }

    private var otherSessionsValue: String {
        report.otherRunningSessions.isEmpty
            ? String(localized: "Keine", bundle: .main)
            : report.otherRunningSessions.map(\.name).joined(separator: ", ")
    }

    private var otherSessionsDetail: String? {
        guard !report.otherRunningSessions.isEmpty else { return nil }
        return String(
            localized: "Ein laufendes Terminal ist kein bewiesener Writer; prüfe nur, ob es dieselbe Arbeit ist.",
            bundle: .main,
        )
    }

    private var instructionsValue: String {
        report.instructionWarnings.isEmpty
            ? String(localized: "Keine offenen Hinweise", bundle: .main)
            : String(localized: "\(report.instructionWarnings.count) Hinweis(e)", bundle: .main)
    }

    private var instructionsDetail: String? {
        guard !report.instructionWarnings.isEmpty else { return nil }
        return report.instructionWarnings.prefix(4).joined(separator: "\n")
    }

    private var usageTitle: String {
        switch report.usage {
        case .loading:
            String(localized: "Wird geladen …", bundle: .main)
        case let .fresh(percent, _), let .stale(percent, _):
            percent.map { String(localized: "\($0) % übrig", bundle: .main) }
                ?? String(localized: "Unbekannt", bundle: .main)
        case .unavailable:
            String(localized: "Nicht verfügbar", bundle: .main)
        case .authRequired:
            String(localized: "Anmeldung nötig", bundle: .main)
        case .unknown:
            String(localized: "Unbekannt", bundle: .main)
        }
    }

    private var usageDetail: String? {
        switch report.usage {
        case .loading, .unknown:
            nil
        case let .fresh(_, plan):
            plan
        case let .stale(_, plan):
            [plan, String(localized: "Die Abfrage ist veraltet.", bundle: .main)]
                .compactMap(\.self).joined(separator: " · ")
        case let .unavailable(message), let .authRequired(message):
            message
        }
    }
}

private struct StartPreflightRow: View {
    enum Tone {
        case normal
        case warning

        /// Board `Sheets`, Startprüfung: passed in `doneText` (filled mark), a hint in `info` (ring).
        var role: CockpitSignal.Role {
            switch self {
            case .normal: .done
            case .warning: .info
            }
        }
    }

    let icon: String
    let title: String
    let value: String
    let detail: String?
    let tone: Tone

    var body: some View {
        HStack(alignment: .top, spacing: CockpitSpacing.small) {
            CockpitSignalRoleMark(tone.role)
                .padding(.top, 2)
            Image(systemName: icon)
                .frame(width: 20)
                .foregroundStyle(CockpitSignal.role(tone.role))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(CockpitSignal.secondary)
                Text(value)
                    .font(.callout)
                    .foregroundStyle(CockpitSignal.paper)
                    .textSelection(.enabled)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(CockpitSignal.secondary)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, CockpitSpacing.medium)
        .padding(.vertical, CockpitSpacing.small)
        .background(CockpitSignal.surface, in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius))
        .accessibilityElement(children: .combine)
        .accessibilityValue(tone == .warning ? tone.role.label : "")
    }
}
