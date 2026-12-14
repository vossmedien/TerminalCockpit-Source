import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation
import SessionFeature
import TerminalHostProtocol
import TerminalHostRuntimeAdapter

/// One app-wide composition state. Native owners keep admission, process effects and Goals.
@MainActor
@Observable
final class CockpitResourceComposition {
    static let shared = CockpitResourceComposition()
    private(set) var sleeps: [SessionID: SessionSleepRecord]
    private(set) var unreadableSleepIDs: Set<SessionID>
    private(set) var starts: [String: CockpitResourceStartRecord]
    private(set) var unreadableStartKeys: Set<String>
    var hostStatus: HostAdmissionStatus?
    var hostReadFailed = true
    @ObservationIgnored var inputJournalReady = false
    @ObservationIgnored var runtimeConfigured = false
    @ObservationIgnored var startWatches: [String: HostStartObservation] = [:]
    @ObservationIgnored var startOwners: [String: UUID] = [:]
    /// A reserved local start nobody began by then ended without a process.
    @ObservationIgnored var unbegunStartLimit: Duration = .seconds(30)
    @ObservationIgnored var cancelledStarts = Set<UUID>()
    @ObservationIgnored var manualStarts = Set<SessionID>()
    @ObservationIgnored var nativeStartContexts: [SessionID: (account: AccountID, project: ProjectID)] = [:]
    @ObservationIgnored var startCancellations: [UUID: CockpitResourceStartCancellation] = [:]
    @ObservationIgnored var lastSleepProbe: [SessionID: Date] = [:]
    /// Pending originals restored from an earlier app run: no caller of theirs survived termination.
    @ObservationIgnored var restoredStartKeys = Set<String>()
    /// Reserve with the original request UUID: the host returns an existing ticket for it.
    @ObservationIgnored var startTicketRecovery: @Sendable (HostStartRequest) throws -> HostStartReservation = {
        try HostStartAdmissionClient().reserve($0)
    }

    private(set) var lastUse: [SessionID: Date]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var explicitResumes = Set<SessionID>()

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        lastUse = CockpitRunningSessionMemory.resourceLastUse(defaults)
        let restored = CockpitRunningSessionMemory.sleepRecords(defaults)
        sleeps = restored.records
        unreadableSleepIDs = restored.unreadable
        let starts = CockpitRunningSessionMemory.resourceStartRecords(defaults)
        self.starts = starts.records
        unreadableStartKeys = starts.unreadable
        restoredStartKeys = Set(starts.records.filter(\.value.isPending).keys)
        if defaults.object(forKey: CockpitInactiveSessionDeactivator.enabledKey) == nil {
            defaults.set(true, forKey: CockpitInactiveSessionDeactivator.enabledKey)
        }
    }

    func blocksPassiveRestore(_ id: SessionID) -> Bool {
        unreadableSleepIDs.contains(id) || sleeps[id]?.blocksPassiveRestore == true
    }

    /// A sleeping or stranded original that inputs, notes, Goals and reopens wake (ADR 0042).
    /// Every wake caller asks this one predicate; an unknown record first settles in maintenance.
    func wakesForInput(_ id: SessionID) -> Bool {
        !unreadableSleepIDs.contains(id) && sleeps[id]?.isResumable == true
    }

    func noteUse(_ id: SessionID) {
        let now = Date()
        lastUse[id] = now
        if !CockpitRunningSessionMemory.recordResourceUse(id, at: now, defaults: defaults) {
            unreadableSleepIDs.insert(id)
        }
    }

    func permitsMaterialization(_ id: SessionID) -> Bool {
        !blocksPassiveRestore(id) || explicitResumes.contains(id)
    }

    /// An explicit resume or wake of this original is under way; other restores of it must wait.
    func isResuming(_ id: SessionID) -> Bool {
        explicitResumes.contains(id)
    }

    func requireMaterialization(_ id: SessionID) throws {
        guard permitsMaterialization(id) else { throw CockpitResourceControlError.sleepProtected }
    }

    func persistSleep(_ record: SessionSleepRecord) async throws {
        let id = record.anchor.reference.id
        do {
            try CockpitRunningSessionMemory.recordSleep(record, defaults: defaults)
            sleeps[id] = record
            unreadableSleepIDs.remove(id)
        } catch {
            // Unconfirmed persistence cannot grant a stop or an automatic replacement launch.
            unreadableSleepIDs.insert(id)
            throw error
        }
    }

    /// Ends a sleep whose original cannot be resumed on the new binding (provider switch). The
    /// tile stays closed; nothing is started.
    func endSleep(_ record: SessionSleepRecord) throws {
        let id = record.anchor.reference.id
        guard sleeps[id] == record else { throw CockpitResourceControlError.bindingChanged }
        do {
            try CockpitRunningSessionMemory.removeSleep(id, defaults: defaults)
            sleeps[id] = nil
            unreadableSleepIDs.remove(id)
        } catch {
            unreadableSleepIDs.insert(id)
            throw error
        }
    }

    func persistStart(_ record: CockpitResourceStartRecord) throws {
        do {
            try CockpitRunningSessionMemory.recordResourceStart(record, defaults: defaults)
            starts[record.key] = record
            unreadableStartKeys.remove(record.key)
        } catch {
            unreadableStartKeys.insert(record.key)
            throw error
        }
    }

    /// Removes a start original whose outcome is settled; only reconciliation calls this.
    func forgetStart(_ key: String) {
        CockpitRunningSessionMemory.removeResourceStart(key, defaults: defaults)
        starts[key] = nil
        restoredStartKeys.remove(key)
    }

    /// Only an explicit, original-bound resume may materialize its one target during the transaction.
    func withExplicitResume<Value>(
        _ record: SessionSleepRecord, operation: @MainActor () async throws -> Value,
    ) async throws -> Value {
        let id = record.anchor.reference.id
        guard !unreadableSleepIDs.contains(id), sleeps[id] == record, record.isResumable,
              explicitResumes.insert(id).inserted else { throw CockpitResourceControlError.sleepProtected }
        defer { explicitResumes.remove(id) }
        return try await operation()
    }
}

enum CockpitResourceControlError: Error, Equatable, LocalizedError {
    case sleepProtected
    case persistenceUnconfirmed
    case bindingChanged
    case startInFlight
    case startUnconfirmed

    var errorDescription: String? {
        switch self {
        case .sleepProtected:
            "Schlaf-/Startzustand ist ungeklärt; Original zuerst über die Sessiondetails abgleichen."
        case .persistenceUnconfirmed:
            "Die Ressourcenfreigabe konnte nicht gespeichert und zurückgelesen werden."
        case .bindingChanged:
            "Die ursprüngliche Session-, Account- oder Prozessbindung wurde inzwischen geändert."
        case .startInFlight:
            "Für diese Session läuft bereits ein Start; dessen Ergebnis wird noch abgeglichen."
        case .startUnconfirmed:
            "Ein früherer Start dieser Session ist noch ungeklärt; kein zweiter Start ausgelöst."
        }
    }
}
