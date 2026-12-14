import CompanionAPI
import Foundation

struct CachedEnvelope: Codable {
    let kind: CompanionItemKind
    let id: String
    let schemaVersion: Int
    let updatedAt: Date
    let payload: Data
}

enum CompanionAppGroup {
    static let identifier = "group.de.exampleorg.TerminalCockpit.Companion"

    static var defaults: UserDefaults {
        UserDefaults(suiteName: identifier) ?? .standard
    }

    static var containerURL: URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
}
