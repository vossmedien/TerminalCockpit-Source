import CodexAPI
import CoreDomain
import DesignSystem
import Foundation
import InstructionFeature
import ReleaseChannelFeature
import SessionFeature
import UsageFeature

enum AccessibilityPresentation {
    static func tileLabel(session: WorkspaceSession, statusTitle: String) -> String {
        String(
            localized: "\(session.project), Kachel \(session.session), Status \(statusTitle)",
            bundle: .main,
        )
    }

    static func tileValue(session: WorkspaceSession, usage: AccountUsageState?) -> String {
        [
            String(localized: "Account \(session.account)", bundle: .main),
            String(localized: "Modell \(session.model)", bundle: .main),
            String(localized: "Reasoning \(session.reasoning)", bundle: .main),
            permissions(session.permissions),
            memory(session.memory, accountID: session.accountID),
            usageSummary(usage),
            instructionSummary(session.instructions),
            restoration(session.restoration),
        ]
        .compactMap(\.self)
        .joined(separator: ". ")
    }

    static func terminalSnapshot(session: WorkspaceSession, lines: [String]) -> String {
        let sourceLines = lines.isEmpty ? session.transcript.map(\.text) : lines
        let excerpt = TerminalAccessibilitySnapshot.sanitized(lines: sourceLines).joined(separator: ". ")
        guard !excerpt.isEmpty else {
            return String(
                localized: "Terminal-Snapshot für \(session.session). Keine sichtbare Ausgabe.",
                bundle: .main,
            )
        }
        return String(localized: "Terminal-Snapshot für \(session.session). \(excerpt)", bundle: .main)
    }

    static func sessionEntryLabel(_ entry: ProjectSessionReference) -> String {
        String(
            localized: "\(entry.title), \(entry.stateTitle), \(entry.account.name)",
            bundle: .main,
        )
    }

    static func sessionEntryValue(_ entry: ProjectSessionReference) -> String {
        [
            entry.model.map { String(localized: "Modell \($0)", bundle: .main) } ?? String(
                localized: "Modell nicht verfügbar",
                bundle: .main,
            ),
            entry.branch.map { String(localized: "Branch \($0)", bundle: .main) }
                ?? String(localized: "Kein Branch", bundle: .main),
            String(localized: "Letzte Aktivität \(date(entry.updatedAt))", bundle: .main),
            entry.lastTask.isEmpty
                ? nil
                : String(localized: "Letzte Aufgabe: \(entry.lastTask)", bundle: .main),
            ThreadOriginPresentation.resolve(entry).detail,
            entry.archived ? String(localized: "Archiviert", bundle: .main) : nil,
            entry.reachability == .available ? nil : String(localized: "Nicht erreichbar", bundle: .main),
        ]
        .compactMap(\.self)
        .joined(separator: ". ")
    }

    static func emptyStateValue(_ state: WorkspaceEmptyState) -> String {
        let actions = [state.primaryAction, state.secondaryAction, state.tertiaryAction]
            .compactMap { $0?.title }
            .joined(separator: ", ")
        guard !actions.isEmpty else { return state.message }
        return String(
            localized: "\(state.message) Verfügbare Aktionen: \(actions).",
            bundle: .main,
        )
    }

    static func settingsTerminalFontValue(_ size: Double) -> String {
        let roundedSize = Int(size.rounded())
        let minimumSize = Int(CockpitTypography.minimumTerminalFontSize)
        let maximumSize = Int(CockpitTypography.maximumTerminalFontSize)
        return String(
            localized: "\(roundedSize) Punkt. Bereich \(minimumSize) bis \(maximumSize) Punkt.",
            bundle: .main,
        )
    }
}

private extension AccessibilityPresentation {
    static func permissions(_ value: SessionPermissionConfiguration) -> String {
        String(
            localized: "Berechtigungen \(value.sandboxMode.title), Rückfragen \(value.approvalPolicy.title)",
            bundle: .main,
        )
    }

    static func memory(_ value: MemoryPackConfiguration, accountID: AccountID) -> String {
        if value.crossesAccountBoundary(sessionAccountID: accountID) {
            return String(localized: "Memory \(value.scope.title), anderer Accountkontext", bundle: .main)
        }
        return String(localized: "Memory \(value.scope.title)", bundle: .main)
    }

    static func instructionSummary(_ snapshot: InstructionSnapshot) -> String {
        if snapshot.hasWarning {
            return String(localized: "Instruktionen benötigen Aufmerksamkeit", bundle: .main)
        }
        if snapshot.loadedCount > 0 {
            return snapshot.loadedCount == 1
                ? String(localized: "1 Instruktionsquelle geladen", bundle: .main)
                : String(localized: "\(snapshot.loadedCount) Instruktionsquellen geladen", bundle: .main)
        }
        if snapshot.detectedCount > 0 {
            return snapshot.isRuntimeVerified
                ? String(localized: "Instruktionsdatei erkannt, nicht geladen", bundle: .main)
                : String(localized: "Instruktionsdatei erkannt, Laufzeit nicht verifiziert", bundle: .main)
        }
        return snapshot.isRuntimeVerified ? String(localized: "Keine Instruktion geladen", bundle: .main) : String(
            localized: "Keine Instruktionsdatei erkannt",
            bundle: .main,
        )
    }

    static func usageSummary(_ state: AccountUsageState?) -> String? {
        switch state {
        case let .fresh(snapshot): String(localized: "Nutzung aktuell, \(remaining(snapshot))", bundle: .main)
        case let .stale(snapshot): String(localized: "Nutzung veraltet, \(remaining(snapshot))", bundle: .main)
        case .loading: String(localized: "Nutzung wird geladen", bundle: .main)
        case let .authRequired(message): String(
                localized: "Anmeldung für Nutzung erforderlich: \(message)",
                bundle: .main,
            )
        case let .unavailable(message): String(
                localized: "Nutzung nicht verfügbar: \(message)",
                bundle: .main,
            )
        case nil: nil
        }
    }

    static func remaining(_ snapshot: AccountUsageSnapshot) -> String {
        let remaining = snapshot.remainingPercent(at: Date()).map { Double(UsageQuota.wholePercent($0)) }
        return remaining.map {
            String(
                localized: "\($0.formatted(.number.precision(.fractionLength(0)))) Prozent frei",
                bundle: .main,
            )
        } ?? String(localized: "kein Quotenfenster gemeldet", bundle: .main)
    }

    static func restoration(_ value: WorkspaceSession.Restoration) -> String? {
        switch value {
        case .none: nil
        case .pending: String(localized: "Wiederherstellung wartet auf Bestätigung", bundle: .main)
        case let .failed(failure): String(
                localized: "Wiederherstellung fehlgeschlagen: \(failure.message)",
                bundle: .main,
            )
        }
    }

    static func date(_ value: Date) -> String {
        value.formatted(.dateTime.day().month(.abbreviated).hour().minute().locale(.autoupdatingCurrent))
    }
}
