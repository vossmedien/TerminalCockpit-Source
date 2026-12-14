import Foundation

extension CockpitGlobalStopPolicy {
    struct StoredState: Codable, Sendable {
        var isStopped: Bool
        var origin: String?

        enum CodingKeys: String, CodingKey { case isStopped, origin }

        func persistedValue() throws -> Any {
            guard isStopped, origin != nil else { return isStopped ? "stopped" : "allowed" }
            return try JSONEncoder().encode(self)
        }

        static func fromPersistedValue(_ value: Any?) throws -> Self {
            guard let value else { return .init(isStopped: false) }
            if let legacy = value as? String, ["stopped", "allowed"].contains(legacy) {
                return .init(isStopped: legacy == "stopped")
            }
            guard let data = value as? Data else { throw CockpitGlobalStopPolicyError.invalidPersistedLatch }
            return try JSONDecoder().decode(Self.self, from: data)
        }
    }
}

extension CockpitGlobalStopPolicy.StoredState {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        isStopped = try values.decode(Bool.self, forKey: .isStopped)
        origin = try? values.decodeIfPresent(String.self, forKey: .origin)
    }
}
