import CockpitInboxFeature
import CoreDomain
import Foundation
import TerminalHostProtocol
import TerminalHostRuntimeAdapter

/// What the composition root can prove about a start original's own tile right now.
enum CockpitStartEvidence: Equatable, Sendable {
    /// The tile's own runtime runs its process: the start outcome is known.
    case running
    /// The original tile is closed; no caller can still use this start.
    case gone
    /// The tile's own frontend runtime has no process (stopped, or about to start anew). Proves
    /// nothing about a native session backend, which may outlive its frontend.
    case ended
    case unknown
}

/// How one uncertain start original that no caller owns any more is settled.
enum CockpitStartResolution: Equatable, Sendable {
    /// `recover` asks the host for the original request UUID first: a lost reserve acknowledgement
    /// may have left a live ticket, which is then released before the record goes.
    case keep, forget, cancel, finish, recover
}

/// The host's current answer for a recorded ticket.
enum CockpitHostTicketRead: Equatable, Sendable {
    case state(HostStartTicket.State)
    /// Host restarted or the settled ticket was evicted: this original can never begin again.
    case gone
    case unreachable
    /// The original never received a ticket.
    case none
}

extension CockpitResourceComposition {
    /// HostStartLedger admits a request only within 300 s of its creation. An older original
    /// without a ticket can never be admitted, and no spawn exists without a begun ticket.
    static let startAdmissionWindow: TimeInterval = 300
    /// Longer than ClaudeCoordinatorEvaluator.timeout (600 s): no earlier one-shot attempt still runs.
    static let coordinatorStartWindow: TimeInterval = 900
    /// HostStartLimits.startupSettlingSeconds is at most 10 s; the host finishes hosted starts itself.
    static let hostedSettleDelay: Duration = .seconds(12)
    /// The host neither holds the request nor admits it any more (older than its window), or it has
    /// no admission ledger at all: no ticket of this original can exist.
    nonisolated static let settledHostAnswers: [HostAdmissionClientError] = [.rejected("invalidRequest"), .unsupported]

    /// The only table that removes start uncertainty. Native session backends (Codex app servers)
    /// may outlive the app, so they settle only on evidence about their own tile.
    static func startResolution(
        _ record: CockpitResourceStartRecord, ticket: CockpitHostTicketRead, evidence: CockpitStartEvidence,
        restored: Bool, now: Date,
    ) -> CockpitStartResolution {
        let age = now.timeIntervalSince(record.request.createdAt)
        let nativeSession = record.scope.hasPrefix("backend/session/")
        let evidence = nativeSession && evidence == .ended ? .unknown : evidence
        switch ticket {
        case .none:
            return evidence != .unknown || age > startAdmissionWindow ? .recover : .keep
        case .unreachable:
            return .keep
        case .gone:
            return nativeSession && evidence == .unknown ? .keep : .forget
        case let .state(state):
            switch state {
            case .finished, .cancelled:
                return .forget
            case .waiting, .reserved:
                // No caller awaits this ticket any more; releasing it frees the host queue.
                return .cancel
            case .starting, .unknown:
                // A restored frontend start has no surviving caller: its PTY-host process is reattached
                // by key (and replaced by key on a new spawn), a local PTY child ended with the app.
                let settled = evidence != .unknown || (record.sessionID == nil
                    ? age > coordinatorStartWindow : restored && !nativeSession)
                return settled ? .finish : .keep
            }
        }
    }

    /// Settles uncertain originals no caller owns any more, each only by its own evidence.
    /// Settled (finished/cancelled) records carry no further information and are removed too.
    func reconcileStaleStarts(
        now: Date = Date(), evidence: (CockpitResourceStartRecord) -> CockpitStartEvidence,
    ) async {
        for (key, record) in starts where startOwners[key] == nil {
            if !record.isPending {
                forgetStart(key)
            } else if record.uncertain {
                await settleStaleStart(key, evidence: evidence(record), now: now)
            }
        }
    }

    func settleStaleStart(_ key: String, evidence: CockpitStartEvidence, now: Date = Date()) async {
        guard let record = starts[key], record.isPending, record.uncertain, startOwners[key] == nil else { return }
        // Own the original for the whole host effect: a new claim of it waits (startInFlight).
        let owner = UUID()
        startOwners[key] = owner
        defer {
            if startOwners[key] == owner {
                startOwners[key] = nil
            }
        }
        let read = await readTicket(record.reservation)
        guard starts[key] == record else { return }
        let resolution = Self.startResolution(
            record, ticket: read, evidence: evidence, restored: restoredStartKeys.contains(key), now: now,
        )
        switch resolution {
        case .keep:
            return
        case .forget:
            forgetStart(key)
        case .recover:
            await recoverTicket(key, record.request, owner: owner)
        case .cancel, .finish:
            guard let reservation = record.reservation else { return }
            try? await settleTicket(key, reservation, cancel: resolution == .cancel, owner: owner)
        }
    }

    /// Releases a ticket a lost reserve acknowledgement may have left, then removes the original.
    private func recoverTicket(_ key: String, _ request: HostStartRequest, owner: UUID) async {
        let recover = startTicketRecovery
        do {
            let recovered = try await Task.detached(priority: .utility) { try recover(request) }.value
            guard stillOwns(key, request, owner) else { return }
            try updateStart(recovered, uncertain: true)
            if [.waiting, .reserved].contains(recovered.ticket.state) {
                try await settleTicket(key, recovered, cancel: true, owner: owner)
            } else if [.finished, .cancelled].contains(recovered.ticket.state) {
                forgetStart(key)
            }
        } catch let error as HostAdmissionClientError where Self.settledHostAnswers.contains(error) {
            if stillOwns(key, request, owner) {
                forgetStart(key)
            }
        } catch { /* The next pass asks the host again. */ }
    }

    private func settleTicket(
        _ key: String, _ reservation: HostStartReservation, cancel: Bool, owner: UUID,
    ) async throws {
        let settled = try await Task.detached(priority: .utility) {
            let client = HostStartAdmissionClient()
            return try cancel ? client.cancel(reservation) : client.finish(reservation)
        }.value
        // A cancel or a new claim of this binding during the await owns the record now.
        guard stillOwns(key, reservation.ticket.request, owner) else { return }
        if [.finished, .cancelled].contains(settled.ticket.state) {
            forgetStart(key)
        } else {
            try updateStart(settled, uncertain: true)
        }
    }

    private func stillOwns(_ key: String, _ request: HostStartRequest, _ owner: UUID) -> Bool {
        startOwners[key] == owner && starts[key]?.request == request
    }

    /// A new start of this tile settles its own earlier unowned originals first, so an explicit reopen
    /// is not refused by a stale record: no hosted process of the tile exists (`reattach` returned
    /// before), and a replacement stops the tile's own local runtime before it spawns.
    func settleEarlierStarts(scope: String, binding: String) async {
        let key = CockpitResourceStartRecord.key(for: binding)
        for (other, record) in starts where other != key && record.scope == scope && record.uncertain {
            await settleStaleStart(other, evidence: .ended)
        }
    }

    /// A hosted start stays `starting` for the host's settling window after the spawn returns.
    func scheduleStartFollowUp(_ key: String) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.hostedSettleDelay)
            await self?.settleStaleStart(key, evidence: .unknown)
        }
    }

    private func readTicket(_ reservation: HostStartReservation?) async -> CockpitHostTicketRead {
        guard let reservation else { return .none }
        do {
            let current = try await Task.detached(priority: .utility) {
                try HostStartAdmissionClient().status(reservation)
            }.value
            return .state(current.ticket.state)
        } catch let error as HostAdmissionClientError {
            switch error {
            case .identityChanged, .rejected, .unsupported: return .gone
            case .unavailable, .invalidResponse: return .unreachable
            }
        } catch {
            return .unreachable
        }
    }
}

extension CockpitRootView {
    /// Runs in the existing tile maintenance pass, independent of the inactivity setting.
    func reconcileStaleResourceStarts() async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return }
        await CockpitResourceComposition.shared.reconcileStaleStarts(evidence: resourceStartEvidence)
        await settleHostQueuedDelegationStarts()
        await endOrphanedHostedCLIs()
        await retireStaleNativeInstructions()
    }

    func resourceStartEvidence(_ record: CockpitResourceStartRecord) -> CockpitStartEvidence {
        guard let id = record.sessionID else { return .unknown }
        guard workspaceSessions.contains(where: { $0.id == id }) else { return .gone }
        guard let lifecycle = runtimeStore.runtime(for: id)?.lifecycle else { return .unknown }
        return lifecycle.isRunning ? .running : .ended
    }
}
