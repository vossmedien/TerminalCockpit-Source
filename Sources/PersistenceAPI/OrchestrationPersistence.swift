import CoreDomain
import Foundation

public protocol OrchestrationPersistence: Sendable {
    func loadOrchestration() async throws -> OrchestrationState

    /// Persists exactly the next revision returned by `loadOrchestration()`.
    /// Callers increment `OrchestrationState.revision` once for each attempted update.
    func saveOrchestration(_ state: OrchestrationState) async throws
}

public enum OrchestrationPersistenceError: Error, Equatable, LocalizedError, Sendable {
    case revisionConflict(expected: Int, actual: Int)
    case stateRevisionMismatch(database: Int, payload: Int)
    case payloadExceedsLimit(bytes: Int, limit: Int)
    case invalidPayload
    case revisionOverflow

    public var errorDescription: String? {
        switch self {
        case let .revisionConflict(expected, actual):
            String(
                localized: "Orchestrierungsrevision \(actual) ist veraltet; erwartet wurde \(expected).",
                bundle: .main,
            )
        case let .stateRevisionMismatch(database, payload):
            String(
                localized: "Orchestrierungsrevisionen stimmen nicht überein (DB \(database), Inhalt \(payload)).",
                bundle: .main,
            )
        case let .payloadExceedsLimit(bytes, limit):
            String(
                localized: "Orchestrierungszustand ist mit \(bytes) Bytes größer als das Limit \(limit).",
                bundle: .main,
            )
        case .invalidPayload:
            String(localized: "Orchestrierungszustand ist nicht lesbar.", bundle: .main)
        case .revisionOverflow:
            String(localized: "Orchestrierungsrevision kann nicht weiter erhöht werden.", bundle: .main)
        }
    }
}
