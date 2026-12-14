import CoreDomain
import CryptoKit
import Foundation
import TerminalHostProtocol
import TerminalHostRuntimeAdapter

struct CockpitResourceStartRecord: Codable, Equatable, Sendable {
    let accountID: AccountID
    let sessionID: SessionID?
    var projectID: ProjectID?
    let scope: String
    let request: HostStartRequest
    var reservation: HostStartReservation?
    var uncertain: Bool
    var updatedAt: Date

    var key: String {
        Self.key(for: request.binding)
    }

    static func key(for binding: String) -> String {
        SHA256.hash(data: Data(binding.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var isPending: Bool {
        uncertain || (reservation.map { [.waiting, .reserved, .starting, .unknown].contains($0.ticket.state) } ?? true)
    }
}

extension CockpitRunningSessionMemory {
    private static let startPrefix = "cockpit.resources.start."

    static func resourceStartRecords(
        _ defaults: UserDefaults,
    ) -> (records: [String: CockpitResourceStartRecord], unreadable: Set<String>) {
        var records: [String: CockpitResourceStartRecord] = [:]
        var unreadable = Set<String>()
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(startPrefix) {
            let id = String(key.dropFirst(startPrefix.count))
            guard let data = value as? Data,
                  let record = try? JSONDecoder().decode(CockpitResourceStartRecord.self, from: data),
                  record.key == id, !record.request.binding.isEmpty, !record.scope.isEmpty,
                  record.reservation.map({ $0.ticket.request == record.request }) ?? true else {
                unreadable.insert(id)
                continue
            }
            var restored = record
            // No suspended caller survives app termination. Reconcile the original before any new generation.
            if restored.isPending {
                restored.uncertain = true
            }
            records[id] = restored
        }
        return (records, unreadable)
    }

    static func removeResourceStart(_ key: String, defaults: UserDefaults) {
        defaults.removeObject(forKey: startPrefix + key)
    }

    static func recordResourceStart(_ record: CockpitResourceStartRecord, defaults: UserDefaults) throws {
        let key = startPrefix + record.key
        let data = try JSONEncoder().encode(record)
        defaults.set(data, forKey: key)
        guard defaults.synchronize(), defaults.data(forKey: key) == data else {
            throw CockpitResourceControlError.persistenceUnconfirmed
        }
    }
}
