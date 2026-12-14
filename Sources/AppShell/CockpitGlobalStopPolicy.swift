import Foundation
import Observation

struct CockpitGlobalStopPermit: Equatable, Sendable {
    fileprivate let generation: UUID
}

struct CockpitStoppedConfigurationPermit: Equatable, Sendable {
    fileprivate let generation: UUID
}

enum CockpitGlobalStopPolicyError: LocalizedError, Equatable {
    case workBlocked
    case stalePermit
    case stopInProgress
    case persistenceReadbackMismatch
    case invalidPersistedLatch
    case persistenceSynchronizationFailed

    var errorDescription: String? {
        switch self {
        case .workBlocked:
            String(
                localized: "Alle Sessions sind gestoppt. Hebe zuerst über „Sessionsteuerung“ die globale Sperre auf.",
                bundle: .main,
            )
        case .stalePermit:
            String(localized: "Die Sessionsteuerung hat sich geändert. Starte die Aktion erneut.", bundle: .main)
        case .stopInProgress:
            String(
                localized: "Der globale Stopp läuft noch. Warte auf seinen Abschluss und versuche es erneut.",
                bundle: .main,
            )
        case .persistenceReadbackMismatch, .invalidPersistedLatch, .persistenceSynchronizationFailed:
            String(
                localized: "Die globale Stoppsperre ist unklar. Prüfe den Sperrstatus in der Sessionsteuerung.",
                bundle: .main,
            )
        }
    }
}

/// A persistent latch; Root applies permits before and after suspended start/resume/send work.
@MainActor
@Observable
final class CockpitGlobalStopPolicy {
    static let persistenceKey = "CockpitGlobalStopLatch.v1"
    static let shared = CockpitGlobalStopPolicy(
        loadState: {
            try StoredState.fromPersistedValue(UserDefaults.cockpit.object(forKey: persistenceKey))
        },
        persistState: {
            try UserDefaults.cockpit.set($0.persistedValue(), forKey: persistenceKey)
            guard UserDefaults.cockpit.synchronize() else {
                throw CockpitGlobalStopPolicyError.persistenceSynchronizationFailed
            }
        },
        autoParkLatch: .shared,
    )

    struct Activation {
        let id: UUID
        let persistenceErrorType: String?
    }

    private(set) var isStopped: Bool
    private(set) var persistenceErrorType: String?
    @ObservationIgnored private let load: @MainActor () throws -> StoredState
    @ObservationIgnored private let persist: @MainActor (StoredState) throws -> Void
    @ObservationIgnored private let autoParkLatch: CockpitScopeStopLatch?
    private var persistedOrigin: CockpitStopOrigin?

    var stopOrigin: CockpitStopOrigin? {
        isStopped && persistenceErrorType == nil ? persistedOrigin : nil
    }

    @ObservationIgnored private let storageFence = CockpitGlobalStopStorageFence()
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var inFlightStops: Set<UUID> = []

    /// Ports are synchronous so the latch and durable write precede the first suspension.
    /// `persist` must durably write the latch; a missing record may load as false.
    convenience init(
        load: @escaping @MainActor () throws -> Bool,
        persist: @escaping @MainActor (Bool) throws -> Void,
        autoParkLatch: CockpitScopeStopLatch? = nil,
    ) {
        self.init(
            loadState: { try .init(isStopped: load()) }, persistState: { try persist($0.isStopped) },
            autoParkLatch: autoParkLatch,
        )
    }

    init(
        loadState: @escaping @MainActor () throws -> StoredState,
        persistState: @escaping @MainActor (StoredState) throws -> Void,
        autoParkLatch: CockpitScopeStopLatch? = nil,
    ) {
        load = loadState
        persist = persistState
        self.autoParkLatch = autoParkLatch
        do {
            let stored = try loadState()
            isStopped = stored.isStopped
            persistedOrigin = stored.origin.flatMap { CockpitStopOrigin(rawValue: $0) }
        } catch {
            isStopped = true
            persistenceErrorType = String(reflecting: type(of: error))
        }
        storageFence.publish(generation: generation, stopped: isStopped)
    }

    func storageAuthorization(_ permit: CockpitGlobalStopPermit?) -> @Sendable () throws -> Void {
        let fence = storageFence
        let expected = permit?.generation
        return { try fence.require(generation: expected) }
    }

    func requireWorkAllowed() throws -> CockpitGlobalStopPermit {
        guard !isStopped else { throw CockpitGlobalStopPolicyError.workBlocked }
        return .init(generation: generation)
    }

    func workPermit() -> CockpitGlobalStopPermit? {
        try? requireWorkAllowed()
    }

    func isCurrent(_ permit: CockpitGlobalStopPermit) -> Bool {
        !isStopped && permit.generation == generation
    }

    func requireWorkAllowed(_ permit: CockpitGlobalStopPermit) throws {
        guard !isStopped else { throw CockpitGlobalStopPolicyError.workBlocked }
        guard permit.generation == generation else { throw CockpitGlobalStopPolicyError.stalePermit }
    }

    /// Read/validate/save configuration while stopped; never authorizes execution.
    func stoppedConfigurationPermit() throws -> CockpitStoppedConfigurationPermit {
        guard isStopped, inFlightStops.isEmpty, persistenceErrorType == nil else {
            throw CockpitGlobalStopPolicyError.stopInProgress
        }
        return .init(generation: generation)
    }

    func requireStoppedConfiguration(_ permit: CockpitStoppedConfigurationPermit) throws {
        guard isStopped, inFlightStops.isEmpty, persistenceErrorType == nil,
              permit.generation == generation else { throw CockpitGlobalStopPolicyError.stalePermit }
    }

    func beginStop() -> Activation {
        beginStop(origin: nil)
    }

    func beginStop(origin: CockpitStopOrigin?) -> Activation {
        let id = UUID()
        inFlightStops.insert(id)
        persistedOrigin = origin
        isStopped = true
        generation = UUID()
        storageFence.publish(generation: generation, stopped: true)
        let parkError = revokeAutoParksIfShared()
        do {
            try writeAndVerify(true)
            persistenceErrorType = parkError
        } catch {
            persistenceErrorType = String(reflecting: type(of: error))
        }
        return .init(id: id, persistenceErrorType: persistenceErrorType ?? parkError)
    }

    func finishStop(_ id: UUID) {
        inFlightStops.remove(id)
        // Completion, failures and cancelled callers never release the latch.
    }

    /// Root may call this only after a separate explicit user decision, never during restore.
    func releaseAfterExplicitUserAction() throws {
        guard inFlightStops.isEmpty else { throw CockpitGlobalStopPolicyError.stopInProgress }
        isStopped = true
        generation = UUID()
        storageFence.publish(generation: generation, stopped: true)
        if let parkError = revokeAutoParksIfShared() {
            persistenceErrorType = parkError
            throw CockpitGlobalStopPolicyError.persistenceReadbackMismatch
        }
        do {
            try writeAndVerify(false)
            persistenceErrorType = nil
            isStopped = false
            storageFence.publish(generation: generation, stopped: false)
        } catch {
            persistenceErrorType = String(reflecting: type(of: error))
            // A write may have changed storage before verification failed. Restore the latch
            // where possible; a failed explicit release must never become an automatic resume.
            try? writeAndVerify(true)
            throw error
        }
    }

    private func revokeAutoParksIfShared() -> String? {
        // Only production shared is composed with shared scope state. Tests use an owned store.
        guard let latch = autoParkLatch else { return nil }
        let sessions = Set((latch.state.autoParks ?? [:]).keys)
        return latch.revokeAutoParks(sessions: sessions, project: nil)
    }

    private func writeAndVerify(_ value: Bool) throws {
        let expected = StoredState(isStopped: value, origin: value ? persistedOrigin?.rawValue : nil)
        try persist(expected)
        let stored = try load()
        guard stored.isStopped == value else { throw CockpitGlobalStopPolicyError.persistenceReadbackMismatch }
        persistedOrigin = value && stored.origin == expected.origin ? persistedOrigin : nil
    }
}
