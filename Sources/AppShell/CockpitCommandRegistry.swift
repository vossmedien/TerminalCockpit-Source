import Foundation

enum CockpitCommandRegistry {
    static let descriptors: [CockpitCommandDescriptor] = baseDescriptors + automationDescriptors + tileDescriptors

    static func descriptor(for id: CockpitCommandID) -> CockpitCommandDescriptor {
        descriptors.first { $0.id == id } ?? descriptors[0]
    }

    static func matches(_ descriptor: CockpitCommandDescriptor, query: String) -> Bool {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return true }
        return [
            descriptor.title,
            descriptor.subtitle,
            descriptor.category.localizedTitle,
            descriptor.category.rawValue,
        ].contains { $0.localizedCaseInsensitiveContains(normalized) }
    }

    private static let tileDescriptors: [CockpitCommandDescriptor] = CockpitCommandID.tileCommands.enumerated()
        .map { index, command in
            descriptor(
                command,
                String(localized: "Kachel \(index + 1) fokussieren", bundle: .main),
                String(localized: "Die sichtbare Session direkt öffnen", bundle: .main),
                "\(index + 1).square",
                .navigation,
                Character(String(index + 1)),
                [.command, .option],
            )
        }

    static func descriptor(
        _ id: CockpitCommandID,
        _ title: String,
        _ subtitle: String,
        _ systemImage: String,
        _ category: CockpitCommandCategory,
        _ key: Character,
        _ modifiers: CockpitShortcutModifiers,
    ) -> CockpitCommandDescriptor {
        CockpitCommandDescriptor(
            id: id,
            title: title,
            subtitle: subtitle,
            systemImage: systemImage,
            category: category,
            shortcut: CockpitShortcut(key: key, modifiers: modifiers),
        )
    }
}
