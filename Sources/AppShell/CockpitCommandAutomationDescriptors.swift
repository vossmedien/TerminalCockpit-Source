import Foundation

extension CockpitCommandRegistry {
    static let automationDescriptors: [CockpitCommandDescriptor] = [
        .init(
            id: .showSchedules,
            title: String(localized: "Geplante Aktionen", bundle: .main),
            subtitle: String(localized: "Zentrale Zeitpläne und Laufhistorie öffnen", bundle: .main),
            systemImage: "calendar.badge.clock",
            category: .management,
            shortcut: .init(key: "s", modifiers: [.command, .option, .shift]),
        ),
        .init(
            id: .scheduleSessionAction,
            title: String(localized: "Aktion für aktuelle Session planen", bundle: .main),
            subtitle: String(
                localized: "Einmaligen oder wiederholten Auftrag mit fester Zielidentität planen",
                bundle: .main,
            ),
            systemImage: "calendar.badge.plus",
            category: .session,
            shortcut: .init(key: "s", modifiers: [.command, .option, .control]),
        ),
        .init(
            id: .showInbox,
            title: String(localized: "Mitteilungszentrale", bundle: .main),
            subtitle: String(localized: "Fragen, Ergebnisse und ignorierte Mitteilungen anzeigen", bundle: .main),
            systemImage: "tray",
            category: .management,
            shortcut: .init(key: "i", modifiers: [.command, .option, .shift]),
        ),
        .init(
            id: .showMail,
            title: String(localized: "Mail durchsuchen", bundle: .main),
            subtitle: String(localized: "Mailprogramm auswählen und einen Projektauftrag vorbereiten", bundle: .main),
            systemImage: "envelope",
            category: .management,
            shortcut: .init(key: "m", modifiers: [.command, .option, .shift]),
        ),
        .init(
            id: .releaseHeldLaunchWork,
            title: String(localized: "Wartende Arbeit fortsetzen", bundle: .main),
            subtitle: String(
                localized: "Nach „Sicher öffnen“ angehaltene Delegationen, Starts, Zeitpläne und Koordinator freigeben",
                bundle: .main,
            ),
            systemImage: "play.circle",
            category: .management,
            shortcut: .init(key: "r", modifiers: [.command, .option, .shift]),
        ),
    ]
}
