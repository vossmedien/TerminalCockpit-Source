import CoreDomain
import Foundation
import PerformanceSupport
import TerminalHostProtocol
import TerminalHostRuntimeAdapter

extension CockpitResourceComposition {
    /// One original action and reservation, shared by terminal and native-runtime callers.
    func reserveStart(
        accountID: AccountID, sessionID: SessionID? = nil, projectID: ProjectID? = nil,
        scope: String, binding: String, userInitiated: Bool,
        validate: @MainActor () async throws -> Void,
    ) async throws -> HostStartReservation {
        var record = try claimResourceStart(
            accountID: accountID, sessionID: sessionID, projectID: projectID,
            scope: scope, binding: binding,
            userInitiated: userInitiated || CockpitRuntimeSwitchAdmission.userInitiated == true,
        )
        let key = record.key
        do {
            // Persist before reserve: a transport failure must retry this UUID, never a new action.
            try persistStart(record)
            try await validate()
            try requireStart(record.request)
            let existing = record.reservation, request = record.request
            let client = HostStartAdmissionClient()
            var reservation = try await Task.detached(priority: .utility) {
                try existing.map(client.status) ?? client.reserve(request)
            }.value
            try await validate()
            try requireStart(request)
            try updateStart(reservation)
            if reservation.ticket.state == .waiting {
                reservation = try await waitForStart(reservation, validate: validate)
            }
            guard reservation.ticket.state == .reserved else { throw CockpitResourceControlError.startUnconfirmed }
            return reservation
        } catch {
            startOwners[key] = nil
            if error is CancellationError || cancelledStarts.contains(record.request.requestID) {
                await cancelStart(key)
            } else {
                record = starts[key] ?? record
                record.uncertain = record.reservation?.ticket.state != .cancelled
                    && record.reservation?.ticket.state != .finished
                record.updatedAt = Date()
                try persistStart(record)
            }
            throw error
        }
    }

    private func claimResourceStart(
        accountID: AccountID, sessionID: SessionID?, projectID: ProjectID?,
        scope: String, binding: String, userInitiated: Bool,
    ) throws -> CockpitResourceStartRecord {
        let key = CockpitResourceStartRecord.key(for: binding)
        // An unreadable original has no trustworthy scope; a different generation cannot bypass it.
        guard unreadableStartKeys.isEmpty else { throw CockpitResourceControlError.startUnconfirmed }
        guard !starts.values.contains(where: {
            $0.isPending && $0.key != key && $0.scope == scope
        }) else { throw CockpitResourceControlError.startUnconfirmed }
        guard startOwners[key] == nil else { throw CockpitResourceControlError.startInFlight }
        startOwners[key] = UUID()
        restoredStartKeys.remove(key) // A caller of this run owns the original from here on.
        let previous = starts[key].flatMap { $0.isPending ? $0 : nil }
        guard previous == nil || (previous?.accountID == accountID && previous?.sessionID == sessionID
            && previous?.projectID == projectID && previous?.scope == scope) else {
            startOwners[key] = nil
            throw CockpitResourceControlError.bindingChanged
        }
        let record = previous ?? .init(
            accountID: accountID, sessionID: sessionID, projectID: projectID, scope: scope,
            // Retained hosts predate the switch: manual intent also removes their warning-only hold.
            request: .init(
                binding: binding,
                intent: userInitiated || !HostMemoryAdmissionPolicy.isEnabled
                    ? .manual : .automatic,
            ),
            reservation: nil, uncertain: false, updatedAt: Date(),
        )
        startCancellations[record.request.requestID] = startCancellations[record.request.requestID]
            ?? CockpitResourceStartCancellation()
        return record
    }

    func requireStart(_ request: HostStartRequest) throws {
        try Task.checkCancellation()
        guard !cancelledStarts.contains(request.requestID) else { throw CancellationError() }
    }

    func waitForStart(
        _ reservation: HostStartReservation, validate: @MainActor () async throws -> Void,
    ) async throws -> HostStartReservation {
        let key = CockpitResourceStartRecord.key(for: reservation.ticket.request.binding)
        if CockpitRuntimeSwitchAdmission.userInitiated == false {
            // Pressure may change after preflight or begin. Release only this unstarted original;
            // automatic switches must not own the app-wide batch while queued, including requeues.
            await cancelStart(key)
            throw CockpitResourceControlError.startUnconfirmed
        }
        let session = starts[key]?.sessionID
        // A planned worker's receipt says it is queued, not failed, while the host holds it.
        if let session {
            CockpitWorkerStartAttempts.noteHostWait(session, reason: reservation.ticket.reason ?? "start queue")
        }
        defer { session.map { CockpitWorkerStartAttempts.noteHostWait($0, reason: nil) } }
        let observation = try await Task.detached(priority: .utility) {
            try HostStartAdmissionClient().watch(reservation)
        }.value
        startWatches[key] = observation
        defer { observation.close(); startWatches[key] = nil }
        return try await withTaskCancellationHandler {
            var current = reservation
            do {
                while current.ticket.state == .waiting {
                    try requireStart(current.ticket.request)
                    current = try await Task.detached(priority: .utility) { try observation.next() }.value
                    try await validate()
                    try requireStart(current.ticket.request)
                    try updateStart(current)
                    if current.ticket.state == .waiting, let session {
                        CockpitWorkerStartAttempts.noteHostWait(session, reason: current.ticket.reason ?? "start queue")
                    }
                }
            } catch where Task.isCancelled {
                // Cancellation closes the watch, which reads as an unavailable host: report the
                // caller's cancellation instead, so its original is cancelled rather than left unknown.
                throw CancellationError()
            }
            if current.ticket.state == .cancelled {
                throw CancellationError()
            }
            return current
        } onCancel: {
            observation.close()
        }
    }

    func updateStart(_ reservation: HostStartReservation, uncertain: Bool = false) throws {
        let key = CockpitResourceStartRecord.key(for: reservation.ticket.request.binding)
        guard var record = starts[key], record.request == reservation.ticket.request else {
            throw CockpitResourceControlError.bindingChanged
        }
        record.reservation = reservation
        record.uncertain = uncertain
        record.updatedAt = Date()
        try persistStart(record)
    }

    func releaseStart(_ reservation: HostStartReservation) {
        startOwners[CockpitResourceStartRecord.key(for: reservation.ticket.request.binding)] = nil
    }

    func cancelStart(_ key: String) async {
        guard let record = starts[key], record.isPending else { return }
        cancelledStarts.insert(record.request.requestID)
        startCancellations[record.request.requestID]?.cancel()
        startWatches[key]?.close()
        do {
            let reservation = try await Task.detached(priority: .utility) {
                let client = HostStartAdmissionClient()
                let original = try record.reservation.map(client.status) ?? client.reserve(record.request)
                return try client.cancel(original)
            }.value
            try updateStart(reservation, uncertain: reservation.ticket.state == .unknown)
            releaseStart(reservation)
        } catch {
            guard var latest = starts[key], latest.request == record.request else { return }
            latest.uncertain = true
            latest.updatedAt = Date()
            try? persistStart(latest)
        }
    }

    func cancelStarts(in sessions: Set<SessionID>, project: ProjectID? = nil) {
        for (key, record) in starts where record.isPending
            && (record.sessionID.map(sessions.contains) == true || (project != nil && record.projectID == project)) {
            cancelledStarts.insert(record.request.requestID)
            startCancellations[record.request.requestID]?.cancel()
            startWatches[key]?.close()
            Task { await cancelStart(key) }
        }
    }

    func cancelAllStarts() {
        for (key, record) in starts where record.isPending {
            cancelledStarts.insert(record.request.requestID)
            startCancellations[record.request.requestID]?.cancel()
            startWatches[key]?.close()
            Task { await cancelStart(key) }
        }
    }
}
