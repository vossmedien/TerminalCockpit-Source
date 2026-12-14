import CodexAPI
import DesignSystem
import Foundation
import SessionFeature
import SwiftUI

struct ProjectSessionRow: View {
    let entry: ProjectSessionReference
    let actions: SessionEntryActions
    var allowsAdvancedActions = true
    var unarchiveState = ProjectSessionUnarchiveState.idle

    var body: some View {
        HStack(spacing: 8) {
            Button(action: entry.archived ? actions.unarchive : actions.open) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Label(entry.title, systemImage: entry.symbol).lineLimit(1)
                        Spacer()
                        if unarchiveState.isRunning {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityHidden(true)
                            Text(String(localized: "Wird wiederhergestellt …", bundle: .main))
                                .foregroundStyle(CockpitSignal.secondary)
                        } else if unarchiveState == .awaitingCatalogConfirmation {
                            Image(systemName: "arrow.clockwise.circle")
                                .foregroundStyle(CockpitSignal.info)
                                .accessibilityHidden(true)
                            Text(String(localized: "Katalog unbestätigt", bundle: .main))
                                .foregroundStyle(CockpitSignal.secondary)
                        } else {
                            Text(entry.stateTitle).foregroundStyle(CockpitSignal.secondary)
                        }
                    }
                    Text(entry.metadata).font(.caption).foregroundStyle(CockpitSignal.secondary).lineLimit(1)
                    Label(originPresentation.title, systemImage: originPresentation.symbol)
                        .font(.caption2)
                        .foregroundStyle(CockpitSignal.secondary)
                        .lineLimit(1)
                        .help(originPresentation.detail)
                    if !entry.lastTask.isEmpty {
                        Text(entry.lastTask).font(.caption).lineLimit(1)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(CockpitRowButtonStyle())
            .disabled(unarchiveState.isRunning)
            .help(helpText)
            if allowsAdvancedActions, !unarchiveState.isRunning {
                SessionEntryActionMenu(
                    actions: actions,
                    title: String(localized: "Sessionaktionen", bundle: .main),
                    archived: entry.archived,
                    unarchiveState: unarchiveState,
                )
                .menuStyle(.borderlessButton)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
        .accessibilityHint(accessibilityHint)
        .modifier(ProjectSessionRowAdvancedAccessibility(
            enabled: allowsAdvancedActions,
            archived: entry.archived,
            unarchiveState: unarchiveState,
            actions: actions,
        ))
    }

    private var helpText: String {
        if unarchiveState.isRunning {
            return String(localized: "Wiederherstellung läuft", bundle: .main)
        }
        if unarchiveState == .awaitingCatalogConfirmation {
            return String(localized: "Betroffenen Accountkatalog erneut laden", bundle: .main)
        }
        let action = entry.archived
            ? String(localized: "Archivierte Session wiederherstellen", bundle: .main)
            : String(localized: "Session öffnen", bundle: .main)
        return "\(action) · \(originPresentation.detail)"
    }

    private var accessibilityLabel: String {
        unarchiveState.isRunning
            ? String(
                localized: "\(entry.title), Wiederherstellung läuft, \(entry.account.name)",
                bundle: .main,
            )
            : AccessibilityPresentation.sessionEntryLabel(entry)
    }

    private var accessibilityValue: String {
        let value = AccessibilityPresentation.sessionEntryValue(entry)
        if unarchiveState.isRunning {
            return String(localized: "Wiederherstellung läuft. \(value)", bundle: .main)
        }
        if unarchiveState == .awaitingCatalogConfirmation {
            return String(
                localized: "Wiederherstellung ausgeführt, Katalogstatus unbestätigt. \(value)",
                bundle: .main,
            )
        }
        return value
    }

    private var accessibilityHint: String {
        if unarchiveState.isRunning {
            return String(localized: "Bitte warte, bis der Sessionkatalog aktualisiert wurde", bundle: .main)
        }
        if unarchiveState == .awaitingCatalogConfirmation {
            return String(
                localized: "Lädt nur den betroffenen Accountkatalog erneut, ohne die Wiederherstellung zu wiederholen",
                bundle: .main,
            )
        }
        if entry.archived {
            return String(localized: "Stellt diese archivierte Session wieder her", bundle: .main)
        }
        return allowsAdvancedActions
            ? String(localized: "Öffnet diese Session in der aktuellen Kachel", bundle: .main)
            : String(localized: "Öffnet diese Session als neue Kachel", bundle: .main)
    }

    private var originPresentation: ThreadOriginPresentation {
        ThreadOriginPresentation.resolve(entry)
    }
}

private struct ProjectSessionRowAdvancedAccessibility: ViewModifier {
    let enabled: Bool
    let archived: Bool
    let unarchiveState: ProjectSessionUnarchiveState
    let actions: SessionEntryActions

    func body(content: Content) -> some View {
        if unarchiveState.isRunning {
            content
        } else if archived {
            content
                .accessibilityAction(named: unarchiveState.restoreActionTitle, actions.unarchive)
                .accessibilityAction(
                    named: unarchiveState.restoreAndOpenActionTitle,
                    actions.unarchiveAndOpen,
                )
        } else if enabled {
            content
                .accessibilityAction(
                    named: String(localized: "In neuer Kachel öffnen", bundle: .main),
                    actions.openInNewTile,
                )
                .accessibilityAction(named: "Fork erstellen", actions.fork)
                .accessibilityAction(named: "Umbenennen", actions.rename)
        } else {
            content
        }
    }
}
