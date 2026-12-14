import AutomationDomain
import Foundation

enum AutomationPayload {
    static func encode(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let text = try String(bytes: encoder.encode(value), encoding: .utf8) else {
            throw AutomationStoreError.invalidInput("Daten konnten nicht kodiert werden.")
        }
        return text
    }

    static func decode<T: Decodable>(_ type: T.Type, _ text: String?) throws -> T {
        guard let text else { throw AutomationStoreError.invalidInput("Fehlender Datenbankeintrag.") }
        return try JSONDecoder().decode(type, from: Data(text.utf8))
    }

    static func checkRevision(actual: Int?, expected: Int?, next: Int) throws {
        guard actual == expected else {
            throw AutomationStoreError.revisionConflict(expected: expected ?? -1, actual: actual ?? -1)
        }
        guard actual != Int.max, next == (actual.map { $0 + 1 } ?? 0) else {
            throw AutomationStoreError.invalidInput("Ungültige Folgerevision.")
        }
    }
}
