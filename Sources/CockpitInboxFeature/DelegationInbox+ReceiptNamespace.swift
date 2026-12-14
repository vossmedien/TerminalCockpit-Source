import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

extension DelegationInbox {
    /// A receipt names itself: a JSON object whose `id` is the file's ID. Anything else under
    /// `delegation-*.json` (another writer's file) is skipped; a receipt that fails to decode still throws.
    static func isReceiptCandidate(_ url: URL, name: String) -> Bool {
        let id = String(name.dropFirst("delegation-".count).dropLast(".json".count))
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return object["id"] as? String == id
    }
}
