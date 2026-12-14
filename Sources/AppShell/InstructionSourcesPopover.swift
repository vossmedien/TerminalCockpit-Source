import DesignSystem
import Foundation
import InstructionFeature
import SwiftUI

struct InstructionSourcesPopover: View {
    let snapshot: InstructionSnapshot

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
                Label("Codex-Instruktionen", systemImage: "doc.text.magnifyingglass")
                    .font(.headline)
                Text(runtimeStatus)
                    .font(.caption)
                    .foregroundStyle(snapshot.hasWarning ? CockpitSignal.role(.review) : CockpitSignal.secondary)
                if snapshot.sources.isEmpty {
                    CockpitSignalEmptyState(
                        String(localized: "Keine Quellen", bundle: .main),
                        systemImage: "doc",
                        message: String(
                            localized: "Im Projekt und Codex-Profil wurde keine unterstützte Datei gefunden.",
                            bundle: .main,
                        ),
                    )
                    .frame(minHeight: 120)
                } else {
                    VStack(alignment: .leading, spacing: CockpitSpacing.small) {
                        ForEach(snapshot.sources) { source in
                            InstructionSourceRow(source: source)
                        }
                    }
                }
                Divider()
                Text(freshness)
                    .font(.caption2)
                    .foregroundStyle(CockpitSignal.secondary)
            }
            .padding(CockpitSpacing.large)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(
            minWidth: 320, idealWidth: 400, maxWidth: .infinity,
            minHeight: 180, idealHeight: 340, maxHeight: .infinity,
        )
        .accessibilityElement(children: .contain)
    }

    private var runtimeStatus: String {
        guard let verification = snapshot.verification else {
            return String(
                localized: "Dateisystem geprüft · Codex-Laufzeit noch nicht verifiziert",
                bundle: .main,
            )
        }
        return String(
            localized:
            "Von Codex verifiziert: \(verification.verifiedAt.formatted(date: .abbreviated, time: .standard))",
            bundle: .main,
        )
    }

    private var freshness: String {
        String(
            localized:
            "Dateisystem zuletzt aktualisiert: \(snapshot.refreshedAt.formatted(date: .omitted, time: .standard))",
            bundle: .main,
        )
    }
}

private struct InstructionSourceRow: View {
    let source: InstructionSource

    var body: some View {
        HStack(alignment: .top, spacing: CockpitSpacing.small) {
            Image(systemName: source.state.symbol)
                .foregroundStyle(source.state.color)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(source.displayPath)
                    .font(.callout.monospaced())
                    .lineLimit(2)
                Text("\(source.scope.title) · \(source.state.title)")
                    .font(.caption)
                    .foregroundStyle(source.state.color)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

private extension InstructionSourceScope {
    var title: String {
        switch self {
        case .global: "Global"
        case .project: String(localized: "Projekt", bundle: .main)
        case .external: String(localized: "Extern", bundle: .main)
        }
    }
}

private extension InstructionSourceState {
    var title: String {
        switch self {
        case .loaded: String(localized: "von Codex geladen", bundle: .main)
        case .changedAfterLoad: String(localized: "nach dem Laden geändert", bundle: .main)
        case .loadedSourceUnavailable: String(localized: "geladen, Datei nicht mehr verfügbar", bundle: .main)
        case .loadedRuntimeOnly: String(localized: "von Codex geladen", bundle: .main)
        case .expectedNotLoaded: String(localized: "erkannt, aber nicht geladen", bundle: .main)
        case .detected: String(localized: "im Dateisystem erkannt", bundle: .main)
        case .shadowed: String(localized: "durch höher priorisierte Datei überschrieben", bundle: .main)
        }
    }

    var symbol: String {
        switch self {
        case .loaded, .loadedRuntimeOnly: "checkmark.circle.fill"
        case .changedAfterLoad, .loadedSourceUnavailable, .expectedNotLoaded: "exclamationmark.triangle.fill"
        case .detected: "questionmark.circle"
        case .shadowed: "arrow.down.right.circle"
        }
    }

    var color: Color {
        switch self {
        case .loaded, .loadedRuntimeOnly: CockpitSignal.role(.done)
        case .changedAfterLoad, .loadedSourceUnavailable, .expectedNotLoaded: CockpitSignal.role(.review)
        case .detected, .shadowed: CockpitSignal.secondary
        }
    }
}
