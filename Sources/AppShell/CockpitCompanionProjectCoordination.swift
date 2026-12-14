import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI

extension CockpitRootView {
    /// A current original F/B binding alone exposes project-chat capability. Built again only on a
    /// change (`CockpitCompanionProjectMemo`). Contacts, work packages, diagnostics and schedules are
    /// overviews the dashboard shows; the mirror carries the lead's chat capability only (AC-I3).
    func companionProjectCoordinationSnapshots(now: Date = Date()) -> [CompanionProjectCoordinationSnapshot] {
        let bindings = Dictionary(workspaceSessions.compactMap { session in
            companionPublishedBinding(for: session, now: now).map { (session.id.rawValue, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let native = orchestration?.nativeDisplaySnapshots(observedAfter: now.addingTimeInterval(-90)) ?? [:]
        let tiles = CockpitCompanionLeadTiles(workspaceSessions)
        let key = CockpitCompanionProjectMemo.Key(
            bindings: bindings, native: native, openSessionIDs: tiles.openSessionIDs,
            replies: companionProjectLeadReplyMessages(), inventoryReady: automaticProjectLeadInventoryIsReady,
            workAllowed: CockpitGlobalStopPolicy.shared.workPermit() != nil,
        )
        var snapshots = CockpitCompanionProjectMemo.shared.snapshots(key: key, tiles: tiles, now: now) { tiles in
            companionProjectCoordination(key: key, tiles: tiles, now: now)
        }
        // Shortcut with a known ceiling: the memo still builds contacts and packages on a change; they
        // are dropped here until the builder itself is cut down.
        for position in snapshots.indices {
            snapshots[position].contacts = nil
            snapshots[position].workPackages = nil
            snapshots[position].schedules = nil
        }
        return snapshots
    }

    /// The build itself: reads observable state and the key's inputs only, never the tile list.
    private func companionProjectCoordination(
        key: CockpitCompanionProjectMemo.Key, tiles: CockpitCompanionLeadTiles, now: Date,
    ) -> [CompanionProjectCoordinationSnapshot] {
        let projects = projectController.listedProjects
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .prefix(Self.companionProjectSnapshotLimit)
        let bindings = key.bindings, native = key.native
        let openLinks = CockpitWorkerLinks.shared.links.filter { key.openSessionIDs.contains($0.key) }
        let index = CockpitCompanionProjectIndex(
            state: orchestration?.state ?? .init(), records: NativeInstructionJournal.shared.records.values,
            links: openLinks,
        )
        return projects.map { project in
            var snapshot = companionProjectCoordinationSnapshot(project, key: key, tiles: tiles, now: now)
            if let state = orchestration?.state {
                CockpitCompanionProjectDetails.populate(
                    &snapshot, native: snapshot.coordinator.flatMap { native[SessionID(rawValue: $0.sessionID)] },
                    state: state, bindings: bindings, now: now, index: index,
                )
                let contacts = companionNativeProjectContacts(
                    project, records: index.records[project.id] ?? [], state: state, bindings: bindings,
                    replies: key.replies, now: now,
                )
                Self.merge(contacts, into: &snapshot)
            }
            let workers = CockpitCompanionProjectDetails.workerPackages(
                projectID: project.id.rawValue, links: index.links[project.id.rawValue] ?? [:],
            )
            if !workers.isEmpty {
                snapshot.workPackages = (snapshot.workPackages ?? []) + workers
            }
            return snapshot
        }
    }

    private static func merge(
        _ contacts: [CompanionCoordinationContact], into snapshot: inout CompanionProjectCoordinationSnapshot,
    ) {
        guard !contacts.isEmpty else { return }
        snapshot.contacts = Array(Dictionary(
            contacts.map { ($0.id, $0) } + (snapshot.contacts ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first },
        ).values)
    }

    private func companionProjectCoordinationSnapshot(
        _ project: PersistedProject, key: CockpitCompanionProjectMemo.Key, tiles: CockpitCompanionLeadTiles,
        now: Date,
    ) -> CompanionProjectCoordinationSnapshot {
        var snapshot = CompanionProjectCoordinationSnapshot(
            projectID: project.id.rawValue, projectPath: project.canonicalPath, title: project.name, observedAt: now,
        )
        guard let orchestration else {
            snapshot.reachability = "unavailable"
            return snapshot
        }
        switch orchestration.projectLeadAssignmentStatus(for: project.id) {
        case let .bound(lead):
            configureBoundCompanionProjectLead(
                &snapshot,
                lead: lead,
                project: project,
                key: key,
                tiles: tiles,
                now: now,
            )
        case let .dormant(assignment):
            configureDormantCompanionProjectLead(
                &snapshot, assignment: assignment, project: project, key: key, now: now,
            )
        case let .provisioning(assignment):
            snapshot.assignment = companionProjectLeadAssignment(
                id: assignment.id, state: "provisioning", revision: assignment.id.uuidString, now: now,
            )
            snapshot.assignment?.originalRequestID = assignment.provisioning?.requestID
            snapshot.reachability = "provisioning"
        case .unassigned:
            snapshot.reachability = "unassigned"
        case .unresolved:
            snapshot.reachability = "unresolved"
        }
        return snapshot
    }

    private func configureBoundCompanionProjectLead(
        _ snapshot: inout CompanionProjectCoordinationSnapshot, lead: ProjectLeadBinding, project: PersistedProject,
        key: CockpitCompanionProjectMemo.Key, tiles: CockpitCompanionLeadTiles, now: Date,
    ) {
        snapshot.assignment = companionProjectLeadAssignment(
            id: lead.id, state: "bound", revision: lead.id.uuidString, now: now,
        )
        // The key's bindings are `companionPublishedBinding` of every open tile at this `now`.
        let session = tiles.session(lead)
        guard let session, let binding = key.bindings[session.id.rawValue],
              binding.leadBindingID == lead.id,
              binding.projectID == project.id.rawValue,
              binding.projectPath == project.canonicalPath else {
            configureUnboundCompanionProjectLead(
                &snapshot, lead: lead, hasTile: session != nil, project: project, key: key, now: now,
            )
            return
        }
        snapshot.coordinator = binding
        snapshot.reachability = "reachable"
        snapshot.supportedCommands = [CompanionProjectCoordinationSnapshot.chatCapability]
    }

    /// A lead without a published F/B binding: Claude never has one, a sleeping lead has no running
    /// frontend, and a read may have failed. Each left the iPhone's project chat without a send
    /// button. It offers the same first request a dormant project does; the wire format is 1744's,
    /// and an additional capability tells a newer phone that a lead exists to take several messages.
    /// A stopped scope stays unavailable; an offer still valid after a stop ends in the Mac's refusal.
    private func configureUnboundCompanionProjectLead(
        _ snapshot: inout CompanionProjectCoordinationSnapshot, lead: ProjectLeadBinding, hasTile: Bool,
        project: PersistedProject, key: CockpitCompanionProjectMemo.Key, now: Date,
    ) {
        snapshot.reachability = "unavailable"
        guard key.inventoryReady, projectController.isReachable(project), key.workAllowed, hasTile,
              !CockpitScopeStopLatch.shared.blocks(session: lead.sessionID, project: project.id) else { return }
        snapshot.assignment = companionProjectLeadAssignment(
            id: lead.id, state: "dormant", revision: lead.id.uuidString, now: now,
        )
        snapshot.reachability = "dormant"
        snapshot.waitReason = CockpitAccountWorkReserve.shared.blocked[lead.accountID] == nil
            ? "Der Lead bekommt deine Nachricht und wird dafür bei Bedarf geweckt."
            : "Der Lead bekommt deine Nachricht, sobald sein Konto wieder frei ist."
        snapshot.supportedCommands = [
            CompanionProjectCoordinationSnapshot.automaticChatCapability,
            CompanionProjectCoordinationSnapshot.leadMessageCapability,
        ]
    }

    private func configureDormantCompanionProjectLead(
        _ snapshot: inout CompanionProjectCoordinationSnapshot, assignment: ProjectLeadAssignment,
        project: PersistedProject, key: CockpitCompanionProjectMemo.Key, now: Date,
    ) {
        snapshot.assignment = companionProjectLeadAssignment(
            id: assignment.id, state: "dormant", revision: assignment.id.uuidString, now: now,
        )
        snapshot.reachability = "dormant"
        guard key.inventoryReady, projectController.isReachable(project), key.workAllowed else { return }
        snapshot.supportedCommands = [CompanionProjectCoordinationSnapshot.automaticChatCapability]
    }

    private func companionProjectLeadAssignment(
        id: UUID, state: String, revision: String, now: Date,
    ) -> CompanionProjectLeadAssignmentSnapshot {
        .init(
            assignmentID: id, state: state, revision: revision, observedAt: now,
            validUntil: now.addingTimeInterval(CompanionMirrorLease.lifetime),
        )
    }

    static func companionProjectReplyCandidate(
        _ receipt: NativeInstructionReceipt, binding: CompanionSessionBinding, commandID: UUID,
        original: CompanionSessionBinding?, request: CompanionProjectChatRequest?,
        assignment: ProjectLeadAssignment?, now: Date,
    ) -> CockpitCompanionProjectLeadReplies.Candidate? {
        guard [.accepted, .resultSubmitted, .verified].contains(receipt.phase),
              let turn = receipt.nativeTurnID, !turn.isEmpty,
              let target = companionProjectOriginalBinding(
                  receipt, binding: binding, commandID: commandID, original: original,
                  request: request, assignment: assignment, now: now,
              ) else { return nil }
        return .init(
            intentID: receipt.intentID, commandID: commandID, turnID: turn, binding: target,
            projectRequest: request,
        )
    }

    private static let companionProjectSnapshotLimit = 128

    private func companionNativeProjectContacts(
        _ project: PersistedProject, records: [NativeInstructionRecord], state: OrchestrationState,
        bindings: [UUID: CompanionSessionBinding], replies: [CompanionChatMessage], now: Date,
    ) -> [CompanionCoordinationContact] {
        let bridge = CockpitCompanion.shared.bridge
        return records.compactMap { record in
            let native = record.receipt
            guard native.target.projectID == project.id, let current = bindings[native.target.sessionID.rawValue]
            else { return nil }
            if let peer = CockpitCompanionProjectDetails.peerContact(
                record, projectID: project.id.rawValue, projectPath: project.canonicalPath, binding: current, now: now,
            ) {
                return peer
            }
            let assignments = (state.settings.projectLeadAssignments ?? []).filter { $0.id == native.receiptID }
            let assignment = assignments.count == 1 ? assignments.first : nil
            let commandID = assignment?.provisioning?.requestID ?? native.receiptID
            let request = bridge.originalProjectRequest(of: commandID)
            let original = bridge.originalTargetBinding(of: commandID)
                ?? bridge.originalProjectReceipt(of: commandID)?.binding
            guard let target = Self.companionProjectOriginalBinding(
                native, binding: current, commandID: commandID, original: original,
                request: request, assignment: assignment, now: now,
            ) else { return nil }
            var contact = CompanionCoordinationContact(
                id: native.intentID, requestID: commandID, sourceSessionID: nil, target: target,
                cause: Self.companionChatMessageStatus(native), createdAt: native.queuedAt,
            )
            contact.sender = record.senderIdentifier
            contact.route = native.authorizationScope
            contact.receipt = CockpitCompanionProjectDetails.receipt(native, commandID: commandID, target: target)
            contact.receipt?.projectRequest = request
            contact.answer = replies.first {
                $0.inReplyTo == commandID && $0.targetBinding == target && $0.projectRequest == request
            }?.text
            return contact
        }
    }
}
