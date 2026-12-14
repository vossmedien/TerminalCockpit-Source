import CockpitInboxFeature
import DesignSystem
import ProjectFeature
import SwiftUI

/// Git projects below the projects root that the Cockpit does not know yet, to take over with a
/// click instead of adding each folder by hand.
struct ProjectDiscoverySheet: View {
    @Environment(\.dismiss) private var dismiss
    let root: String?
    let existingPaths: Set<String>
    let add: ([URL]) async -> Void
    @State private var candidates: [URL]?
    @State private var selected = Set<URL>()
    @State private var isAdding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(
                String(localized: "Projekte aus dem Projektordner übernehmen", bundle: .main),
                systemImage: "folder.badge.plus",
            )
            .font(.cockpitSignal(.title3))
            Text(root ?? String(localized: "Kein Projekt-Stammordner bekannt.", bundle: .main))
                .font(.caption).foregroundStyle(CockpitSignal.secondary).textSelection(.enabled)
            content.frame(minHeight: 160, maxHeight: .infinity)
            HStack {
                if let candidates, !candidates.isEmpty {
                    Button(selected.count == candidates.count
                        ? String(localized: "Keine auswählen", bundle: .main)
                        : String(localized: "Alle auswählen", bundle: .main)) {
                            selected = selected.count == candidates.count ? [] : Set(candidates)
                        }
                        .buttonStyle(CockpitSignalCapsuleButtonStyle())
                }
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main)) { dismiss() }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "\(selected.count) übernehmen", bundle: .main)) {
                    isAdding = true
                    Task {
                        await add(selected.sorted { $0.path < $1.path })
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(CockpitSignalActionButtonStyle())
                .disabled(selected.isEmpty || isAdding)
            }
        }
        .padding(24)
        .cockpitResizableSheet(minWidth: 440, idealWidth: 580, minHeight: 340, idealHeight: 480)
        .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if let candidates {
            if candidates.isEmpty {
                CockpitSignalEmptyState(
                    String(localized: "Alle Projekte sind schon da", bundle: .main), systemImage: "checkmark.circle",
                )
            } else {
                List(candidates, id: \.self) { url in
                    Toggle(isOn: binding(for: url)) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(url.lastPathComponent).foregroundStyle(CockpitSignal.paper)
                            Text(relativeFolder(url)).font(.caption).foregroundStyle(CockpitSignal.secondary)
                        }
                    }
                    .listRowBackground(CockpitSignal.surface)
                }
                .scrollContentBackground(.hidden)
                .cockpitSignalSurface(radius: CockpitRadius.panel)
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func binding(for url: URL) -> Binding<Bool> {
        Binding(get: { selected.contains(url) }, set: { isOn in
            if isOn {
                selected.insert(url)
            } else {
                selected.remove(url)
            }
        })
    }

    private func relativeFolder(_ url: URL) -> String {
        guard let root else { return url.deletingLastPathComponent().path }
        return url.deletingLastPathComponent().path.replacingOccurrences(of: root + "/", with: "")
    }

    private func load() async {
        guard let root else {
            candidates = []
            return
        }
        let known = existingPaths
        candidates = await Task.detached(priority: .userInitiated) {
            ProjectDiscovery.repositories(under: URL(fileURLWithPath: root)).filter { !known.contains($0.path) }
        }.value
    }
}
