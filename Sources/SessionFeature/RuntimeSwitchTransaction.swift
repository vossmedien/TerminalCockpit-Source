import CoreDomain
import Foundation
import PersistenceAPI

public struct RuntimeSwitchIntent: Codable, Equatable, Sendable {
    public let requestID: UUID
    public let source: PersistedSessionReference
    public let sourceTarget: SessionRuntimeTarget
    public let target: SessionRuntimeTarget
    public let turnPolicy: SessionHandoffTurnPolicy
    public let sourceWasRunning: Bool
    public let activatesTarget: Bool
    public let acceptanceNonce: UUID

    public init(
        requestID: UUID, source: PersistedSessionReference, sourceTarget: SessionRuntimeTarget,
        target: SessionRuntimeTarget, turnPolicy: SessionHandoffTurnPolicy,
        sourceWasRunning: Bool, activatesTarget: Bool = true, acceptanceNonce: UUID = UUID(),
    ) {
        self.requestID = requestID
        self.source = source
        self.sourceTarget = sourceTarget
        self.target = target
        self.turnPolicy = turnPolicy
        self.sourceWasRunning = sourceWasRunning
        self.activatesTarget = activatesTarget
        self.acceptanceNonce = acceptanceNonce
    }

    /// Observation time and nonce are fixed by the first claim, not new intent on a transport retry.
    public func matches(_ other: Self) -> Bool {
        var left = source
        var right = other.source
        left.updatedAt = .distantPast
        right.updatedAt = .distantPast
        return requestID == other.requestID && left == right && sourceTarget == other.sourceTarget
            && target == other.target && turnPolicy == other.turnPolicy && activatesTarget == other.activatesTarget
    }
}

public enum RuntimeSwitchPhase: String, Codable, Sendable {
    case preparing, prepared, quiescing, quiesced, starting, awaitingAcceptance, committing, committed
    case rollingBack, rolledBack, held

    public var isTerminal: Bool {
        self == .committed || self == .rolledBack
    }
}

public struct RuntimeSwitchTransaction: Codable, Equatable, Sendable {
    public let intent: RuntimeSwitchIntent
    public internal(set) var revision: UInt64 = 0
    public internal(set) var phase: RuntimeSwitchPhase = .preparing
    public internal(set) var goal: RuntimeHandoffGoal?
    public internal(set) var handoff: RuntimeHandoffFile?
    public internal(set) var target: PersistedSessionReference?
    public internal(set) var failure: String?

    public init(intent: RuntimeSwitchIntent) {
        self.intent = intent
    }
}

public struct RuntimeSwitchPreparation: Sendable {
    public let goal: RuntimeHandoffGoal?
    public let handoff: RuntimeHandoffFile

    public init(goal: RuntimeHandoffGoal?, handoff: RuntimeHandoffFile) {
        self.goal = goal
        self.handoff = handoff
    }
}

public protocol RuntimeSwitchLease: Sendable {
    func release()
}

public protocol RuntimeSwitchTransactionStoring: Sendable {
    func acquire(sessionID: SessionID) async throws -> any RuntimeSwitchLease
    func begin(_ intent: RuntimeSwitchIntent) async throws -> RuntimeSwitchTransaction
    func save(_ transaction: RuntimeSwitchTransaction, expectedRevision: UInt64) async throws
    func pending() async throws -> [RuntimeSwitchTransaction]
}

public struct RuntimeSwitchAdapterCapabilities: Sendable {
    public let resume: Bool
    public let setModel: Bool
    public let exportTranscript: Bool
    public let startWithHandoff: Bool
    public let goal: Bool

    public init(resume: Bool, setModel: Bool, exportTranscript: Bool, startWithHandoff: Bool, goal: Bool) {
        self.resume = resume
        self.setModel = setModel
        self.exportTranscript = exportTranscript
        self.startWithHandoff = startWithHandoff
        self.goal = goal
    }
}

/// One provider contract. Native operations keep their existing grants and process provenance.
@MainActor
public protocol RuntimeSwitchAdapting {
    var capabilities: RuntimeSwitchAdapterCapabilities { get }
    func authorize(_ transaction: RuntimeSwitchTransaction) throws
    func prepare(_ transaction: RuntimeSwitchTransaction) async throws -> RuntimeSwitchPreparation
    func quiesce(_ transaction: RuntimeSwitchTransaction) async throws -> RuntimeHandoffFile
    /// Checkpoint the exact target identity BEFORE any target process can start.
    func start(
        _ transaction: RuntimeSwitchTransaction,
        checkpoint: @escaping @MainActor (PersistedSessionReference) async throws -> Void,
    ) async throws
    func confirmAcceptance(_ transaction: RuntimeSwitchTransaction) async throws -> Bool
    func commit(_ transaction: RuntimeSwitchTransaction) async throws
    /// Must prove the target writer ended before restoring or resuming the source.
    func rollback(_ transaction: RuntimeSwitchTransaction) async throws
    /// Observe interrupted effects. Never replay an uncertain native start or input.
    func recover(_ transaction: RuntimeSwitchTransaction) async throws -> RuntimeSwitchRecovery
    /// A running delivery that must not be cut off. Nil means nothing is being delivered; the switch
    /// then proceeds unchanged. Adapters that do not know deliveries keep the nil default.
    func deliveryInProgress(_ transaction: RuntimeSwitchTransaction) async throws -> String?
}

public extension RuntimeSwitchAdapting {
    func deliveryInProgress(_: RuntimeSwitchTransaction) async throws -> String? {
        nil
    }
}

public enum RuntimeSwitchRecovery: Sendable {
    case awaitingAcceptance
    case rollback
    case held(String)
}

public enum RuntimeSwitchTransactionError: Error, LocalizedError, Equatable, Sendable {
    case busy, conflict, invalidState, unavailable, acceptancePending
    /// A delivery is running for the project; stopping now would cut it off (SPAR-AC-9).
    case deliveryRunning(String)

    public var errorDescription: String? {
        switch self {
        case .busy: "Für diese Kachel läuft bereits ein Laufzeitwechsel."
        case .conflict: "Diese Request-ID gehört bereits zu einer anderen Wechselabsicht."
        case .invalidState: "Die gespeicherte Wechselbindung ist widersprüchlich; keine Laufzeit gestartet."
        case .unavailable: "Der Laufzeitwechsel konnte nicht dauerhaft gespeichert werden."
        case .acceptancePending: "Ziel gestartet; Kontext- und Goalübernahme noch nicht bestätigt."
        case let .deliveryRunning(reason): "Kein Wechsel: \(reason) Erst nach der Auslieferung wechseln."
        }
    }
}
