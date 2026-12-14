import CoreDomain
import CryptoKit
import Foundation
import PersistenceAPI
import ProjectFeature

/// Native control envelope only; the app validates v1's scheduling payload before any effect.
/// An external caller's request carries the origin `SessionControlAuthority.admit` gave it; native
/// sources carry none (`.legacy` is written as no field, so their receipts keep their old bytes).
public struct ScheduleControlRequest: Codable, Equatable, Sendable {
    public let apiVersion: Int
    public let id: String
    public let caller: ScheduleControlSource
    public let operation: String
    public let payloadJSON: String
    public let origin: ControlOrigin

    public init(
        apiVersion: Int,
        id: String,
        caller: ScheduleControlSource,
        operation: String,
        payloadJSON: String,
        origin: ControlOrigin = .legacy,
    ) throws {
        guard apiVersion == 1, let uuid = UUID(uuidString: id), caller.isWellFormed,
              Self.admits(origin, for: caller),
              ["list", "get", "create", "update", "enable", "disable", "cancel", "run_once"].contains(operation),
              payloadJSON.utf8.count <= 65536,
              (try? JSONSerialization.jsonObject(with: Data(payloadJSON.utf8))) is [String: Any]
        else { throw ScheduleControlError.invalid }
        self.apiVersion = apiVersion; self.id = uuid.uuidString.lowercased(); self.caller = caller
        self.operation = operation; self.payloadJSON = payloadJSON; self.origin = origin.canonical
    }

    /// A native source never carries an origin. An external one carries its own agent's proof, or
    /// `.legacy` only as the unwritten draft that gives `admit` the binding; the app refuses legacy.
    private static func admits(_ origin: ControlOrigin, for caller: ScheduleControlSource) -> Bool {
        switch origin.canonical {
        case .legacy: true
        case let .external(agent, _): caller.externalAgentID == agent
        case .managed, .app: false
        }
    }
}

extension ScheduleControlRequest: ControlledRequest {
    /// The proof binds the request ID, the operation and the exact payload, so it fits no other content.
    public var controlBinding: ControlBinding {
        let digest = SHA256.hash(data: Data(payloadJSON.utf8)).map { String(format: "%02x", $0) }.joined()
        return .init(requestID: id, kind: .scheduleControl, target: "\(operation):\(digest)")
    }
}

public struct ScheduleControlReceipt: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case queued, applying, applied, refused, unknown }
    public let request: ScheduleControlRequest
    public var phase: Phase
    public var updatedAt: Date
    public var outputJSON: String?
    public var detail: String?
}

public enum ScheduleControlError: LocalizedError, Equatable {
    case invalid, conflict, notFound, busy, unavailable, denied

    public var errorDescription: String? {
        switch self {
        case .invalid: "INVALID_SCHEDULE_REQUEST: Ungültiger oder nicht unterstützter v1-Auftrag."
        case .conflict: "REQUEST_CONFLICT: ID, Inhalt, Bindung oder Quittungszustand widersprechen dem Original."
        case .notFound: "REQUEST_NOT_FOUND: Keine Quittung für diese genaue native Quelle."
        case .busy: "REQUEST_BUSY: Gleiche ID und gleichen Inhalt beibehalten."
        case .unavailable: "SCHEDULE_CONTROL_UNAVAILABLE: Kein frisch verbundener nativer Consumer."
        case .denied: "SCHEDULE_CONTROL_DENIED: Quelle, Ziel, Rechte, STOP oder Reserve erlauben den Auftrag nicht."
        }
    }
}
