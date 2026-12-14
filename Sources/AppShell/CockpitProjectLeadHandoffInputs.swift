import CoreDomain
import CryptoKit
import Foundation
import OrchestrationFeature

/// Where a user's message to a project's lead goes once that lead changed.
enum CockpitProjectLeadInputRoute: Equatable {
    case stays
    /// The same lead on its other account: the same intent follows.
    case sameLead(ProjectLeadBinding)
    /// Another lead, or none bound yet: `CockpitProjectLeadPendingMessages` hands it over once.
    case currentLead
    /// The lead's tile moved on and its binding follows at the next upkeep: it waits, it does not fall away.
    case awaitsRebind
}

/// Inputs being moved, so a pass neither repeats an attempt nor races the delivery loop.
@MainActor
enum CockpitProjectLeadInputFollowMemory {
    static var following = Set<String>()
    /// Failed bindings of an assigned tile: it keeps no message waiting silently for good.
    static var failedAdoptions: [SessionID: Int] = [:]
}

extension CockpitRootView {
    /// A message never sent belongs to the project's lead, not to one conversation: every path that
    /// changes a binding ends here, and so does an input already left behind before a restart. `unknown`
    /// and `submitted` have left the Cockpit, and a device instruction has its own scope; neither moves.
    static func projectLeadInputRoute(
        _ receipt: NativeInstructionReceipt, status: ProjectLeadAssignmentStatus?, tileMovedOn: Bool = false,
        currentLeadTakesInput: Bool = true,
    ) -> CockpitProjectLeadInputRoute {
        guard let old = receipt.projectLead, followsAnyLead(receipt) else { return .stays }
        switch status {
        case let .bound(current):
            if current == old {
                return tileMovedOn ? .awaitsRebind : .stays
            }
            if let sameLead = accountTransferDestination(from: old, to: current, account: current.accountID) {
                return .sameLead(sameLead)
            }
            // The pending store has no deadline: a message goes there only for a lead that can take it.
            // STOP, reserve, pause or a closed project therefore keeps it waiting, never delivering.
            return currentLeadTakesInput ? .currentLead : .awaitsRebind
        case .dormant, .provisioning:
            return .currentLead
        case .unresolved:
            // A binding being stored: the moment passes, and nothing may refuse the message meanwhile.
            return .awaitsRebind
        case .unassigned, nil:
            return .stays
        }
    }

    /// An unsent user message waits for the project's lead, not for one tile. A Mac message and an
    /// iPhone project-chat message are the same user intent. The live device permit cannot move with
    /// the lead, so the copy carries the device's durable grant (`CockpitForwardedDeviceGrants`): it is
    /// typed only while pair, level and STOP still allow it, and a recorded revocation refuses it
    /// visibly. A restart alone revokes nothing, so the copy is not lost (bbd176d8a).
    static func followsAnyLead(_ receipt: NativeInstructionReceipt) -> Bool {
        guard receipt.followsAccountTransfer, let lead = receipt.projectLead else { return false }
        if receipt.authorizationScope == ProjectLeadBinding.userInstructionScope {
            return receipt.authorizationID == lead.id.uuidString
        }
        return receipt.authorizationScope == CockpitCompanionQueuedInstructions.directScope
            && receipt.receiptID == UUID(uuidString: receipt.intentID)
            && receipt.authorizationID == receipt.intentID
    }

    func projectLeadInputRoute(_ receipt: NativeInstructionReceipt) -> CockpitProjectLeadInputRoute {
        guard let old = receipt.projectLead else { return .stays }
        let status = orchestration?.projectLeadAssignmentStatus(for: old.projectID)
        let currentTakesInput: Bool = {
            guard case let .bound(current) = status else { return true }
            return projectLeadSession(current).map { !scopeStopped($0) } == true
        }()
        // Campaign texts follow like any user message (#17 option 1, user decision 27.11.2026); the
        // campaign adopts the copy at the new lead (`CockpitProjectLeadCampaignFollow`).
        return Self.projectLeadInputRoute(
            receipt, status: status,
            tileMovedOn: projectLeadSession(old) == nil
                && workspaceSessions.contains { $0.id == old.sessionID && $0.projectID == old.projectID },
            currentLeadTakesInput: currentTakesInput,
        )
    }

    func followsCurrentProjectLead(_ receipt: NativeInstructionReceipt) -> Bool {
        projectLeadInputRoute(receipt) != .stays
    }

    /// Runs with the queued-input loop, also for a lead that is closed and delivers nothing.
    func followProjectLeadChanges() {
        guard didBootstrapWorkspace else { return }
        CockpitForwardedDeviceGrants.shared.watchRevocations()
        pruneDeviceGrants()
        correctForwardedLeadInputDetails()
        settleReturnedProjectLeadCopies()
        for record in NativeInstructionJournal.shared.waitingRecords()
            where Self.followsAnyLead(record.receipt) {
            let intent = record.receipt.intentID
            guard let old = record.receipt.projectLead, projectLeadInputRoute(record.receipt) != .awaitsRebind,
                  followsCurrentProjectLead(record.receipt),
                  !CockpitNativeThreadMutation.isInProgress(old.sessionID),
                  CockpitProjectLeadInputFollowMemory.following.insert(intent).inserted else { continue }
            Task {
                defer { CockpitProjectLeadInputFollowMemory.following.remove(intent) }
                do {
                    try await followProjectLeadInput(record)
                } catch {
                    CockpitOrchestrationLog.logger.error("lead input \(intent, privacy: .public) stays waiting")
                }
            }
        }
    }

    /// Exactly once: the next intent derives from this one, so a repeat finds the same message. The
    /// old intent closes by compare-and-set after the hand-over is durable; a send that won that race
    /// takes the copy back, and an expiry that won it leaves none.
    func followProjectLeadInput(_ snapshot: NativeInstructionRecord) async throws {
        let journal = NativeInstructionJournal.shared
        guard let record = try await journal.lookup(snapshot.receipt.intentID), record.receipt.phase == .waiting,
              let old = record.receipt.projectLead else { return }
        let receipt = record.receipt
        switch projectLeadInputRoute(receipt) {
        case .stays:
            return
        case .awaitsRebind:
            throw SessionInputNotReady()
        case let .sameLead(current):
            _ = try await journal.rebindAccount(receipt.intentID, to: current)
            return
        case .currentLead:
            break
        }
        let next = Self.followedProjectLeadIntent(receipt.intentID)
        let message = CockpitProjectLeadPendingMessages.Message(
            id: next, projectID: old.projectID, text: record.text, queuedAt: receipt.queuedAt,
        )
        let destination = currentProjectLeadBinding(of: old)
        // Durable before the old intent closes: the copy never exists without the device's grant.
        carryDeviceGrant(receipt, to: next)
        try await Self.handOverProjectLeadInput(
            message, journalHolds: journal.lookup(next.uuidString) != nil,
            store: CockpitProjectLeadPendingMessages.shared,
        ) {
            _ = try await journal.transition(
                receipt.intentID, to: .rejected, detail: leadInputForwarded(destination),
                forwardedTo: destination,
            )
        }
        finishProjectLeadHandOver(receipt, destination: destination)
        deliverPendingProjectLeadMessages()
    }

    /// After the old intent closed: the phone follows the copy and the old tile reports no loss.
    func finishProjectLeadHandOver(_ receipt: NativeInstructionReceipt, destination: ProjectLeadBinding?) {
        guard let old = receipt.projectLead else { return }
        let next = Self.followedProjectLeadIntent(receipt.intentID)
        CockpitCompanionQueuedInstructions.follow(receipt.receiptID, to: next)
        // The old tile may never run again; its entry would expire and report a loss that did not happen.
        let links = CockpitWorkerLinks.shared
        if let entry = links.queuedInputs[old.sessionID]?.first(where: { $0.nativeIntentID == receipt.intentID }) {
            links.acknowledgeInput(entry, for: old.sessionID)
        }
        reportForwardedCompanionInstruction(receipt, destination: destination)
        CockpitOrchestrationLog.logger.notice("""
        lead input \(receipt.intentID, privacy: .public) follows the current lead as \
        \(next.uuidString, privacy: .public)
        """)
    }

    /// The project's current lead, when a hand-over can name it now. Without one the message stays
    /// in the pending store and follows as soon as a lead is bound.
    private func currentProjectLeadBinding(of old: ProjectLeadBinding) -> ProjectLeadBinding? {
        guard case let .bound(current) = orchestration?.projectLeadAssignmentStatus(for: old.projectID),
              current != old, projectLeadSession(current).map({ !scopeStopped($0) }) == true
        else { return nil }
        return current
    }

    /// Every closed hand-over says what happened, never that it was refused. The named form is only
    /// used while it is still true; the correction pass below replaces it otherwise.
    static var leadInputForwardedNeutral: String {
        String(localized: "An den aktuellen Projekt-Lead weitergereicht.", bundle: .main)
    }

    /// The user reads who actually received the message, not that it was refused.
    func leadInputForwarded(_ destination: ProjectLeadBinding?) -> String {
        guard let destination else { return Self.leadInputForwardedNeutral }
        let lead = projectLeadSession(destination)
            .map { SessionDisplayName.label(for: $0, among: workspaceSessions) }
            ?? String(destination.sessionID.rawValue.uuidString.prefix(8))
        return String(localized: "Weitergereicht an \(lead).", bundle: .main)
    }

    /// A named destination is true only while the message stays there. The continuation is the next
    /// intent's receipt: delivered at another lead, or handed on again, means the claim is stale.
    /// No continuation yet keeps the claim: the copy is still on its way to that lead.
    static func forwardedLeadInputClaimHolds(
        _ destination: ProjectLeadBinding, successor: NativeInstructionReceipt?,
    ) -> Bool {
        guard let successor else { return true }
        guard successor.projectLead == destination else { return false }
        return successor.forwardedTo.map { $0 == destination } ?? true
    }

    /// A closed intent cannot wait for a later truth: once its continuation shows another lead, the
    /// receipt says the neutral fact, and the iPhone's still-revisable notice follows. Rejected stays
    /// rejected, the compare-and-set keeps every field and only the text changes.
    func correctForwardedLeadInputDetails() {
        let journal = NativeInstructionJournal.shared
        for record in journal.records.values {
            let receipt = record.receipt
            guard receipt.phase == .rejected, let destination = receipt.forwardedTo,
                  receipt.detail != Self.leadInputForwardedNeutral else { continue }
            let successor = journal.records[Self.followedProjectLeadIntent(receipt.intentID).uuidString]?.receipt
            guard !Self.forwardedLeadInputClaimHolds(destination, successor: successor) else { continue }
            reportForwardedCompanionInstruction(receipt, destination: nil)
            Task {
                _ = try? await journal.transition(
                    receipt.intentID, to: .rejected, detail: Self.leadInputForwardedNeutral,
                    forwardedTo: destination,
                )
            }
        }
    }

    /// The live permit ends here; the copy goes on under the durable grant `carryDeviceGrant` recorded.
    /// The Mac reports the hand-over under the command it knows and keeps watching the new receipt.
    func reportForwardedCompanionInstruction(
        _ receipt: NativeInstructionReceipt, destination: ProjectLeadBinding?,
    ) {
        guard receipt.authorizationScope == CockpitCompanionQueuedInstructions.directScope,
              let commandID = UUID(uuidString: receipt.intentID) else { return }
        CockpitCompanionExecutionRegistry.release(receipt.intentID)
        let detail = leadInputForwarded(destination)
        CockpitCompanion.shared.bridge.explainCommand(commandID, detail, waitsForFreeInput: true)
        // Still a wait: the receipt at the new lead reports its own delivery under the same command.
        _ = CockpitCompanion.shared.bridge.settleWaitingCommand(
            commandID, reason: .alreadyProcessed, detail: detail, waitsForFreeInput: true,
        )
    }

    /// The copy stays claimed until `close` decides, so no delivery pass can send it before then.
    static func handOverProjectLeadInput(
        _ message: CockpitProjectLeadPendingMessages.Message, journalHolds: Bool,
        store: CockpitProjectLeadPendingMessages, close: () async throws -> Void,
    ) async throws {
        guard store.claim(message.id) else { throw SessionInputNotReady() }
        defer { store.release(message.id) }
        if !journalHolds {
            store.add(message)
        }
        do {
            try await close()
        } catch {
            if !journalHolds {
                store.remove(message.id)
            }
            throw error
        }
    }

    static func followedProjectLeadIntent(_ intentID: String) -> UUID {
        let bytes = Array(SHA256.hash(data: Data("lead-follow:\(intentID)".utf8)).prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        ))
    }
}
