import DesignSystem
import Foundation
import SessionFeature
import SwiftUI

extension ProjectSessionPicker {
    var footer: some View {
        HStack(spacing: CockpitSpacing.small) {
            Text("\(filteredEntries.count) von \(entries.count) Sessions").foregroundStyle(CockpitSignal.secondary)
            Spacer()
            if state == .partialFailure {
                Label(failureTitle, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(CockpitSignal.actionText)
                    .lineLimit(1)
                    .help(failureHelp)
                    .accessibilityLabel(String(localized: "Teilweise geladen", bundle: .main))
                    .accessibilityValue(failureHelp)
            }
            if selectedUnarchiveState.isRunning {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(String(localized: "Wiederherstellung läuft", bundle: .main))
            }
            if allowsAdvancedActions, let entry = selectedEntry, !actions.unarchiveState(entry).isRunning {
                selectedActionMenu(entry)
            }
            if selectedEntry?.archived == true {
                Button(unarchiveAndOpenTitle, action: activateSelectedAndOpen)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .disabled(selectedUnarchiveState.isRunning)
                    .accessibilityHint(unarchiveAndOpenAccessibilityHint)
            }
            Button(primaryActionTitle, action: activateSelected)
                .buttonStyle(CockpitSignalActionButtonStyle())
                .disabled(selectedEntry == nil || selectedUnarchiveState.isRunning)
                .accessibilityHint(primaryActionAccessibilityHint)
        }
        .font(.caption)
    }

    var filteredEntries: [ProjectSessionReference] {
        let visibleEntries = showsArchived ? entries : entries.filter { !$0.archived }
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return visibleEntries }
        return visibleEntries.filter {
            [
                $0.title,
                $0.lastTask,
                $0.account.name,
                $0.branch ?? "",
                ThreadOriginPresentation.resolve($0).searchableText,
            ]
            .contains { $0.localizedCaseInsensitiveContains(term) }
        }
    }

    @ViewBuilder
    var selectedThreadContext: some View {
        if let entry = selectedEntry {
            let presentation = ThreadOriginPresentation.resolve(entry)
            Label(presentation.detail, systemImage: presentation.symbol)
                .font(.caption2)
                .foregroundStyle(CockpitSignal.secondary)
                .lineLimit(1)
                .help(presentation.detail)
                .accessibilityLabel(String(localized: "Thread-Herkunft", bundle: .main))
                .accessibilityValue(presentation.detail)
        }
    }

    @ViewBuilder
    var emptySessionList: some View {
        let trimmedSearch = search.trimmingCharacters(in: .whitespacesAndNewlines)
        Group {
            if !trimmedSearch.isEmpty {
                CockpitSignalEmptyState(
                    String(localized: "Keine passenden Sessions", bundle: .main),
                    systemImage: "magnifyingglass",
                    message: String(localized: "Suchfilter \(trimmedSearch)", bundle: .main),
                )
            } else if state == .partialFailure {
                CockpitSignalEmptyState(
                    String(localized: "Sessionkatalog unvollständig", bundle: .main),
                    systemImage: "exclamationmark.triangle",
                    message: failureHelp,
                    actionTitle: String(localized: "Accounts & Anmeldung …", bundle: .main),
                ) {
                    closeThen(actions.authenticate)
                }
                .accessibilityValue(failureHelp)
            } else {
                CockpitSignalEmptyState(
                    String(localized: "Noch keine Sessions", bundle: .main),
                    systemImage: "rectangle.stack.badge.plus",
                    message: String(
                        localized:
                        "Für dieses Projekt wurden noch keine Codex-Threads gefunden. Starte eine neue Session.",
                        bundle: .main,
                    ),
                )
                .accessibilityValue(String(localized: "Kein Suchfilter", bundle: .main))
            }
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .multilineTextAlignment(.center)
    }

    var selectedEntry: ProjectSessionReference? {
        filteredEntries.first { $0.id == selectedID } ?? filteredEntries.first
    }

    var pickerAccessibilityValue: String {
        let selected = selectedEntry.map {
            let origin = ThreadOriginPresentation.resolve($0)
            return String(localized: "Ausgewählt: \($0.title). \(origin.detail)", bundle: .main)
        } ?? String(localized: "Keine Session ausgewählt", bundle: .main)
        return String(
            localized: "\(filteredEntries.count) von \(entries.count) Sessions sichtbar. \(selected).",
            bundle: .main,
        )
    }

    var failureTitle: String {
        guard let failure = failures.first else { return String(localized: "Account nicht erreichbar", bundle: .main) }
        return "\(failure.account.name): \(failure.message)"
    }

    var failureHelp: String {
        let details = failures.map { "\($0.account.name): \($0.message)" }.joined(separator: "\n")
        return String(
            localized: "\(details)\nNächster Schritt: Accountverbindung prüfen und den Katalog neu laden.",
            bundle: .main,
        )
    }

    var primaryActionTitle: String {
        if selectedEntry?.archived == true {
            return selectedUnarchiveState.restoreActionTitle
        }
        return String(localized: "Öffnen", bundle: .main)
    }

    var primaryActionAccessibilityHint: String {
        if selectedUnarchiveState.isRunning {
            return String(localized: "Wiederherstellung läuft. Bitte warten.", bundle: .main)
        }
        if selectedEntry?.archived == true, selectedUnarchiveState == .awaitingCatalogConfirmation {
            return String(
                localized: "Lädt nur den betroffenen Accountkatalog erneut und führt keine Wiederherstellung aus",
                bundle: .main,
            )
        }
        return selectedEntry?.archived == true
            ? String(localized: "Stellt die ausgewählte archivierte Session wieder her", bundle: .main)
            : String(localized: "Öffnet die ausgewählte Session", bundle: .main)
    }

    var unarchiveAndOpenTitle: String {
        selectedUnarchiveState.restoreAndOpenActionTitle
    }

    var unarchiveAndOpenAccessibilityHint: String {
        selectedUnarchiveState == .awaitingCatalogConfirmation
            ? String(
                localized: "Lädt nur den betroffenen Accountkatalog erneut und öffnet erst nach Bestätigung",
                bundle: .main,
            )
            : String(
                localized: "Stellt die Session wieder her und öffnet sie erst nach Katalogbestätigung",
                bundle: .main,
            )
    }

    var selectedUnarchiveState: ProjectSessionUnarchiveState {
        selectedEntry.map(actions.unarchiveState) ?? .idle
    }
}
