import BoardFeature
import Foundation
import SwiftUI

/// The stored project limit for "In Arbeit" (board plan §9.4, user decision of 9 November 2026): one
/// JSON value in the app defaults, so a settings change holds for the next start and the overview
/// without a restart. An installation without a value is migrated to the standard of four.
enum CockpitBoardWIPLimitStore {
    static let key = "cockpit.board.wip-limits"

    static func load(_ defaults: UserDefaults = .cockpit) -> BoardWIPLimitSettings {
        let stored = defaults.string(forKey: key).map { Data($0.utf8) }
        let (settings, needsWrite) = BoardWIPLimitSettings.migrated(from: stored)
        if needsWrite {
            save(settings, defaults)
        }
        return settings
    }

    static func save(_ settings: BoardWIPLimitSettings, _ defaults: UserDefaults = .cockpit) {
        defaults.set(encoded(settings), forKey: key)
    }

    /// Reads a raw value as `@AppStorage` holds it; empty or unreadable is the standard.
    static func decoded(_ raw: String) -> BoardWIPLimitSettings {
        BoardWIPLimitSettings.migrated(from: raw.isEmpty ? nil : Data(raw.utf8)).settings
    }

    static func encoded(_ settings: BoardWIPLimitSettings) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(settings)).flatMap { String(bytes: $0, encoding: .utf8) } ?? ""
    }
}

/// Settings section: the standard limit per project and an own value for each repository on the board.
struct BoardWIPLimitSettingsSection: View {
    @AppStorage(CockpitBoardWIPLimitStore.key) private var raw = ""
    private let board = CockpitBoardOverviewSource.shared

    var body: some View {
        let settings = CockpitBoardWIPLimitStore.decoded(raw)
        Section(String(localized: "Board", bundle: .main)) {
            limitStepper(
                String(localized: "Gleichzeitig „In Arbeit“ je Projekt", bundle: .main),
                value: settings.standardLimit,
                identifier: "settings.board.wipLimit.standard",
            ) { value in update { $0.setStandardLimit(value) } }
            ForEach(repositories, id: \.self) { repository in
                let isOwn = settings.hasOwnLimit(forRepository: repository)
                HStack {
                    limitStepper(
                        isOwn ? repository : repository + " · " + String(localized: "Standard", bundle: .main),
                        value: settings.limit(forRepository: repository),
                        identifier: "settings.board.wipLimit.\(repository)",
                    ) { value in update { $0.setLimit(value, forRepository: repository) } }
                    if isOwn {
                        Button(String(localized: "Standard", bundle: .main)) {
                            update { $0.setLimit(nil, forRepository: repository) }
                        }
                        .accessibilityLabel(String(localized: "Auf Standard zurücksetzen", bundle: .main))
                        .accessibilityIdentifier("settings.board.wipLimit.reset.\(repository)")
                    }
                }
            }
            Text(String(
                localized: """
                Ist die Grenze erreicht, bleibt eine Karte in „Bereit“. Ein Projekt ohne eigenen Wert \
                folgt dem Standard. Hostlast, Konto- und Reservegrenzen gelten weiter.
                """,
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .task {
            if raw.isEmpty {
                raw = CockpitBoardWIPLimitStore.encoded(CockpitBoardWIPLimitStore.load())
            }
        }
    }

    private var repositories: [String] {
        Set(board.entries.map { $0.item.reference.repository.lowercased() }).sorted()
    }

    private func limitStepper(
        _ title: String, value: Int, identifier: String, set: @escaping (Int) -> Void,
    ) -> some View {
        Stepper(
            value: Binding(get: { value }, set: set), in: BoardWIPLimits.projectLimitRange,
        ) {
            LabeledContent(title) {
                Text(verbatim: "\(value)").monospacedDigit()
            }
        }
        .accessibilityIdentifier(identifier)
    }

    private func update(_ change: (inout BoardWIPLimitSettings) -> Void) {
        var settings = CockpitBoardWIPLimitStore.decoded(raw)
        change(&settings)
        raw = CockpitBoardWIPLimitStore.encoded(settings)
    }
}
