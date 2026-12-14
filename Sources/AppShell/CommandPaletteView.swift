import CockpitInboxFeature
import DesignSystem
import Foundation
import ProjectFeature
import SessionInsightFeature
import SwiftUI

/// One row of the palette: a static command or a real session, project or question.
enum CommandPaletteSelection: Hashable {
    case command(CockpitCommandID)
    case target(String)
}

struct CommandPaletteView: View {
    let actions: CockpitCommandActions
    var targets: [CockpitPaletteTarget] = []
    /// Resolves history search hits to rows; nil leaves the history search off.
    var historyTargets: (([SessionHistoryHit]) -> [CockpitPaletteTarget])?
    var openTarget: (CockpitPaletteTarget) -> Void = { _ in }
    let dismiss: () -> Void

    @State private var query = ""
    @State private var selection = CommandPaletteSelection.command(.showPalette)
    @State private var history = CockpitPaletteHistory()
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            header
            TextField(String(localized: "Befehl suchen", bundle: .main), text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .onSubmit(performSelection)
                .onKeyPress(.downArrow) {
                    moveSelection(by: 1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    moveSelection(by: -1)
                    return .handled
                }
            List(selection: $selection) {
                if !filteredTargets.isEmpty {
                    Section(String(localized: "Sessions, Projekte und Fragen", bundle: .main)) {
                        ForEach(filteredTargets) { target in
                            CommandPaletteTargetRow(target: target, open: { open(target) })
                                .tag(CommandPaletteSelection.target(target.id))
                        }
                    }
                }
                // An empty header above the history hits reads like a missing result.
                if !filtered.isEmpty {
                    Section(String(localized: "Befehle", bundle: .main)) {
                        ForEach(filtered) { descriptor in
                            CommandPaletteRow(
                                descriptor: descriptor,
                                title: actions.title(for: descriptor.id),
                                isEnabled: actions.isEnabled(descriptor.id),
                                perform: { perform(descriptor.id) },
                            )
                            .tag(CommandPaletteSelection.command(descriptor.id))
                        }
                    }
                }
                if historyTargets != nil, history.phase != .idle {
                    Section {
                        ForEach(historyRows) { target in
                            CommandPaletteTargetRow(target: target, open: { open(target) })
                                .tag(CommandPaletteSelection.target(target.id))
                        }
                    } header: {
                        Text(String(localized: "Im Verlauf", bundle: .main))
                    } footer: {
                        historyFooter
                    }
                }
            }
            .listStyle(.inset)
            .frame(minHeight: 280)
            footer
        }
        .padding(CockpitSpacing.large)
        .frame(width: 560, height: 390)
        .onAppear {
            searchFocused = true
            selection = selections.first ?? .command(.showPalette)
        }
        .onChange(of: query) {
            selection = selections.first ?? .command(.showPalette)
            if historyTargets != nil {
                history.update(query: query)
            }
        }
        .onChange(of: history.hits.count) {
            if !selections.contains(selection) {
                selection = selections.first ?? .command(.showPalette)
            }
        }
        .onDisappear { history.cancel() }
        .onExitCommand(perform: dismiss)
    }

    private var filtered: [CockpitCommandDescriptor] {
        CockpitCommandRegistry.descriptors.filter {
            $0.id != .showPalette
                && actions.isVisible($0.id)
                && actions.matches($0.id, query: query)
        }
    }

    private var filteredTargets: [CockpitPaletteTarget] {
        CockpitPaletteTargets.matching(targets, query: query)
    }

    private var historyRows: [CockpitPaletteTarget] {
        historyTargets?(history.hits) ?? []
    }

    /// Rows in display order, for the arrow keys and the initial selection.
    private var selections: [CommandPaletteSelection] {
        filteredTargets.map { .target($0.id) } + filtered.map { .command($0.id) } + historyRows.map { .target($0.id) }
    }

    private func performSelection() {
        switch selection {
        case let .command(command):
            guard filtered.contains(where: { $0.id == command }) else { return }
            perform(command)
        case let .target(id):
            guard let target = (filteredTargets + historyRows).first(where: { $0.id == id }) else { return }
            open(target)
        }
    }

    /// Where the history search stands; it never claims completeness it did not reach.
    @ViewBuilder private var historyFooter: some View {
        switch history.phase {
        case .idle:
            EmptyView()
        case .searching:
            Text(String(localized: "Durchsuche Verlauf …", bundle: .main))
        case let .partial(inspected):
            HStack {
                Text(String(localized: "\(inspected) Dateien durchsucht; ältere noch nicht", bundle: .main))
                Button(String(localized: "Weitersuchen", bundle: .main)) { history.searchFurther() }
                unreachableNote
            }
        case .complete:
            if history.hits.isEmpty {
                Text(String(localized: "Keine Treffer im Verlauf", bundle: .main))
            }
            unreachableNote
        }
    }

    @ViewBuilder private var unreachableNote: some View {
        if history.unreachableFiles > 0 {
            Text(String(localized: "\(history.unreachableFiles) ältere Dateien nicht durchsucht", bundle: .main))
        }
    }

    private var header: some View {
        HStack {
            Label("Schnellaktionen", systemImage: "command")
                .font(.cockpitSignal(.title3))
            Spacer()
            Text(CockpitCommandRegistry.descriptor(for: .showPalette).shortcut?.displayName ?? "")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack {
            Text(String(localized: "↑↓ auswählen · ↩ ausführen · esc schließen", bundle: .main))
            Spacer()
            if !actions.isPrimaryWindow {
                Label(String(localized: "Zweitfenster ist schreibgeschützt", bundle: .main), systemImage: "lock")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func moveSelection(by offset: Int) {
        let rows = selections
        guard !rows.isEmpty else { return }
        let current = rows.firstIndex(of: selection) ?? 0
        selection = rows[min(max(current + offset, 0), rows.count - 1)]
    }

    private func open(_ target: CockpitPaletteTarget) {
        guard target.isEnabled else { return }
        dismiss()
        Task { @MainActor in
            await Task.yield()
            openTarget(target)
        }
    }

    private func perform(_ command: CockpitCommandID) {
        guard actions.isEnabled(command) else { return }
        dismiss()
        Task { @MainActor in
            await Task.yield()
            actions.perform(command)
        }
    }
}

private struct CommandPaletteRow: View {
    let descriptor: CockpitCommandDescriptor
    let title: String
    let isEnabled: Bool
    let perform: () -> Void

    var body: some View {
        Button(action: perform) {
            HStack(spacing: CockpitSpacing.medium) {
                Image(systemName: descriptor.systemImage)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(descriptor.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: CockpitSpacing.medium)
                Text(descriptor.shortcut?.displayName ?? "")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(CockpitRowButtonStyle())
        .disabled(!isEnabled)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(descriptor.shortcut?.displayName ?? "")")
        .accessibilityHint(isEnabled ? descriptor.subtitle : String(
            localized: "Im aktuellen Fensterkontext nicht verfügbar",
            bundle: .main,
        ))
    }
}

private struct CommandPaletteTargetRow: View {
    let target: CockpitPaletteTarget
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: CockpitSpacing.medium) {
                Image(systemName: target.systemImage)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(target.title)
                        .lineLimit(1)
                    Text(target.disabledReason ?? target.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: CockpitSpacing.medium)
            }
            .contentShape(.rect)
        }
        .buttonStyle(CockpitRowButtonStyle())
        .disabled(!target.isEnabled)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(target.title)
        .accessibilityHint(target.disabledReason ?? target.detail)
    }
}
