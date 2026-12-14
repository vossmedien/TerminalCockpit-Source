import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

/// TC#230 & TC#245: evaluates `owned_files` and exclusive `device:<name>` resource overlaps against
/// active writers so conflicting delegations wait instead of being declined, resume once the holder
/// reports or cancels, and honor `allow_overlap` only for file overlaps (never exclusive devices).
extension WorkerAdmission {
    enum OverlapDisposition: Equatable {
        case allowed
        case needsWorktree
        case wait(DelegationDependencyError)
        case refuse(claimID: String, files: [String])
    }

    /// Decides whether an overlap waits (both sides name files/devices and holder is a real delegation),
    /// starts immediately (`allowOverlap` for file overlaps only), or stays refused (empty/reserved claim).
    static func evaluate(
        ownedFiles: [String], inWorktree: Bool, running: [Running], allowOverlap: String? = nil,
        ticket: (String) -> Int? = { _ in nil },
    ) -> OverlapDisposition {
        guard !running.isEmpty else { return .allowed }
        guard inWorktree else { return .needsWorktree }
        switch scanOverlaps(ownedFiles: ownedFiles, running: running) {
        case .none:
            return .allowed
        case let .refuse(claimID, files):
            return .refuse(claimID: claimID, files: files)
        case let .device(claimID, devices):
            return .wait(.deviceBusy(holder: formattedHolder(claimID, ticket: ticket), devices: devices))
        case let .files(claimID, files):
            if let reason = allowOverlap?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                return .allowed
            }
            return .wait(.overlap(holder: formattedHolder(claimID, ticket: ticket), files: files))
        }
    }

    private enum OverlapScan {
        case none
        case refuse(claimID: String, files: [String])
        case device(claimID: String, devices: [String])
        case files(claimID: String, files: [String])
    }

    private static func scanOverlaps(ownedFiles: [String], running: [Running]) -> OverlapScan {
        var firstDevice: (claimID: String, devices: [String])?
        var firstFile: (claimID: String, files: [String])?
        for worker in running {
            let shared = DelegationContract.overlapping(ownedFiles, worker.ownedFiles)
            guard !shared.isEmpty || ownedFiles.isEmpty || worker.ownedFiles.isEmpty else { continue }
            guard !ownedFiles.isEmpty, !worker.ownedFiles.isEmpty, !worker.reserved, !shared.isEmpty else {
                return .refuse(claimID: worker.delegationID, files: shared)
            }
            let devices = DelegationContract.overlappingDevices(ownedFiles, worker.ownedFiles)
            if !devices.isEmpty {
                firstDevice = firstDevice ?? (worker.delegationID, devices)
            } else {
                firstFile = firstFile ?? (worker.delegationID, shared)
            }
        }
        if let hit = firstDevice {
            return .device(claimID: hit.claimID, devices: hit.devices)
        }
        return firstFile.map { .files(claimID: $0.claimID, files: $0.files) } ?? .none
    }

    private static func formattedHolder(_ claimID: String, ticket: (String) -> Int?) -> String {
        let bareID = claimID.hasPrefix("worker-handoff:")
            ? String(claimID.dropFirst("worker-handoff:".count)) : claimID
        return ticket(bareID).map { "\(bareID) (#\($0))" } ?? bareID
    }
}

extension CockpitDelegationDependencies {
    enum OverlapReadiness: Equatable {
        case ready
        case waiting(reason: String)
    }

    /// Returns the active overlap/device-busy wait error, or nil when the request may proceed.
    static func overlapWait(
        _ request: DelegationRequest,
        writers: [WorkerAdmission.Running],
        ticket: (String) -> Int? = { _ in nil },
    ) -> DelegationDependencyError? {
        guard let ownedFiles = request.contract?.ownedFiles, !ownedFiles.isEmpty else { return nil }
        if case let .wait(error) = WorkerAdmission.evaluate(
            ownedFiles: ownedFiles, inWorktree: true, running: writers,
            allowOverlap: request.allowOverlap, ticket: ticket,
        ) {
            return error
        }
        return nil
    }

    /// Pure check for the existing deferral cycle: waits while an active writer still holds an
    /// overlapping file or exclusive device claim, and wakes once the holder reported/cancelled.
    static func overlapReady(
        _ request: DelegationRequest,
        writers: [WorkerAdmission.Running],
        ticket: (String) -> Int? = { _ in nil },
    ) -> OverlapReadiness {
        guard let error = overlapWait(request, writers: writers, ticket: ticket) else { return .ready }
        return .waiting(reason: error.localizedDescription)
    }
}

extension CockpitDelegationDeferrals {
    static func deviceConflictEventID(for delegationID: String) -> String {
        "device-conflict|" + delegationID
    }

    /// Posts or updates one visible Inbox event while a delegation waits on an exclusive `device:<name>`
    /// resource; skips unchanged repeats so periodic cycles never spam the Inbox (TC#245).
    @discardableResult
    static func recordDeviceConflictInInbox(
        delegationID: String,
        devices: [String],
        reason: String,
        source: InboxSource?,
        now: Date = Date(),
    ) -> Bool {
        guard !devices.isEmpty else { return false }
        let id = deviceConflictEventID(for: delegationID)
        let deviceList = devices.joined(separator: ", ")
        let title = "Gerät belegt · " + deviceList
        let body = "\(reason)\n\nDelegation: \(delegationID)"
        if let existing = CockpitFinishedWork.completions.last(where: { $0.id == id }),
           existing.status == .waiting, existing.body == body, existing.title == title {
            return false
        }
        let createdAt = CockpitFinishedWork.completions.last(where: { $0.id == id })?.createdAt ?? now
        CockpitFinishedWork.completions.removeAll { $0.id == id }
        CockpitFinishedWork.completions.append(InboxEvent(
            id: id, kind: .failure, status: .waiting, title: title, body: body,
            source: source ?? InboxSource(label: deviceList), createdAt: createdAt, updatedAt: now,
        ))
        return true
    }

    /// Marks an open device-conflict Inbox event resolved once the device is free or the wait ends.
    /// Also checks `mirrored` (persisted Inbox projection) so conflicts opened before a restart resolve cleanly.
    @discardableResult
    static func resolveDeviceConflictInInbox(
        delegationID: String,
        mirrored: [InboxItem] = [],
        now: Date = Date(),
    ) -> Bool {
        let id = deviceConflictEventID(for: delegationID)
        let open = CockpitFinishedWork.completions.last { $0.id == id }
            ?? mirrored.first { $0.id == id }?.event
        guard var existing = open, existing.status != .resolved else { return false }
        existing.status = .resolved
        existing.updatedAt = now
        CockpitFinishedWork.completions.removeAll { $0.id == id }
        CockpitFinishedWork.completions.append(existing)
        return true
    }
}

extension CockpitRootView {
    func checkWriterOverlap(
        ownedFiles: [String], inWorktree: Bool, running: [WorkerAdmission.Running],
        allowOverlap: String?, project: ProjectID,
    ) throws {
        switch WorkerAdmission.evaluate(
            ownedFiles: ownedFiles, inWorktree: inWorktree, running: running,
            allowOverlap: allowOverlap, ticket: Self.boundBoardTicketNumber,
        ) {
        case .allowed, .needsWorktree:
            break
        case let .wait(error):
            throw error
        case let .refuse(claimID, files):
            throw overlapRejection(claimID, files, writers: running, project: project)
        }
    }

    func activeOverlapWriters(
        in project: ProjectID, excluding delegation: String, parent: SessionID,
    ) -> [WorkerAdmission.Running] {
        let records = NativeInstructionJournal.shared.records
        return Self.autonomousWriters(
            live: liveWriterClaims(in: project),
            launches: Self.journalWriterClaims(records.values, project: project.rawValue, excluding: ""),
            launchParent: { records[$0]?.receipt.launchPlan?.parentSessionID },
            parent: parent, excluding: delegation, ended: { launchClaimEnded($0) },
        )
    }

    static func boundBoardTicketNumber(of delegationID: String) -> Int? {
        CockpitBoardLeadBindings.shared.book.ticket(of: delegationID)?.number
            ?? CockpitBoardOverviewSource.shared.entries.first {
                $0.item.binding?.delegationID == delegationID
            }?.item.reference.number
    }

    func recordDeviceConflictInInbox(
        for delegationID: String, devices: [String], reason: String, requester: SessionID?,
    ) {
        let source = requester.flatMap { id in
            workspaceSessions.first { $0.id == id }
        }.map { session in
            InboxSource(
                label: session.project, projectID: session.projectID, sessionID: session.id,
                accountID: session.accountID, threadID: session.threadID,
            )
        }
        CockpitDelegationDeferrals.recordDeviceConflictInInbox(
            delegationID: delegationID, devices: devices, reason: reason, source: source,
        )
    }

    func resolveDeviceConflictInInbox(for delegationID: String) {
        let mirrored = automation?.inboxProjection.mirroredItems ?? []
        CockpitDelegationDeferrals.resolveDeviceConflictInInbox(delegationID: delegationID, mirrored: mirrored)
    }

    func overlapPrerequisiteCleared(_ request: DelegationRequest) -> Bool {
        guard let requester = requester(of: request) else {
            resolveDeviceConflictInInbox(for: request.id)
            return true
        }
        let project = request.targetProject.flatMap {
            Self.resolveDelegationProject($0, in: projectController.listedProjects)
        }?.id ?? requester.projectID
        let writers = activeOverlapWriters(in: project, excluding: request.id, parent: requester.id)
        guard let error = CockpitDelegationDependencies.overlapWait(
            request, writers: writers, ticket: Self.boundBoardTicketNumber,
        ) else {
            resolveDeviceConflictInInbox(for: request.id)
            return true
        }
        let reason = error.localizedDescription
        CockpitDelegationDeferrals.noteWaiting(request.id, reason: reason)
        postOverlapWaitComment(for: request.id, reason: reason)
        if !error.busyDevices.isEmpty {
            recordDeviceConflictInInbox(
                for: request.id, devices: error.busyDevices, reason: reason, requester: requester.id,
            )
        } else {
            resolveDeviceConflictInInbox(for: request.id)
        }
        return false
    }
}

extension OrchestratorAction {
    /// Takes the request's contract (completing a planned one) and its `allow_overlap` reason (TC#230).
    mutating func adoptRequestTerms(of request: DelegationRequest) {
        contract = (contract ?? request.contract)?.completed(with: request.contract)
        let effectiveMode = request.agentMode ?? request.contract?.agentMode
        if let effectiveMode {
            if contract != nil, contract?.agentMode == nil {
                contract?.agentMode = effectiveMode
            }
            if effectiveMode == .plan {
                planFirst = true
            }
            agentMode = effectiveMode.rawValue
        }
        skipInterview = true
        allowOverlap = request.allowOverlap
    }
}
