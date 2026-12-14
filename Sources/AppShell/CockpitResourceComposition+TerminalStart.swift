import CoreDomain
import Foundation
import TerminalAPI
import TerminalHostProtocol
import TerminalHostRuntimeAdapter
import TerminalSwiftTermAdapter

struct CockpitPreparedResourceStart {
    let kind: TerminalResourceStartKind
    let reservation: HostStartReservation?
    /// A host from before start admission: the start runs unreserved, as it did then.
    var legacyHost = false
}

extension CockpitResourceComposition {
    func prepareTerminalStart(
        _ terminal: any TerminalResourceStartControlling, session: WorkspaceSession,
        configuration: TerminalLaunchConfiguration, validate: @MainActor () async throws -> Void,
    ) async throws -> CockpitPreparedResourceStart {
        try await validate()
        let kind = try await terminal.resourceStartKind(configuration)
        try await validate()
        if kind == .reattach {
            return .init(kind: kind, reservation: nil)
        }
        try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
        // The other Mac's host admits its own starts (ADR 0063); a local ticket would not exist there.
        if kind == .remote {
            return .init(kind: kind, reservation: nil)
        }
        try await prepareManagementHost()
        try await validate()
        if await hostLacksAdmission() {
            return .init(kind: kind, reservation: nil, legacyHost: true)
        }
        let binding = try terminalStartBinding(session, configuration: configuration)
        let scope = "frontend/session/\(session.id.rawValue)"
        await settleEarlierStarts(scope: scope, binding: binding)
        try await validate()
        let reservation = try await reserveStart(
            accountID: session.accountID, sessionID: session.id, projectID: session.projectID,
            scope: scope, binding: binding,
            userInitiated: manualStarts.contains(session.id), validate: {
                try await validate()
                try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
            },
        )
        return .init(kind: kind, reservation: reservation)
    }

    func prepareManagementHost() async throws {
        try await Task.detached(priority: .utility) {
            guard let host = TerminalHostClient.bundled() else { throw HostClientError.unavailable }
            try host.prepareResourceManagement()
        }.value
    }

    /// A host started before start admission existed keeps serving existing and new sessions
    /// until it ends after its last one (ADR 0028); 1600 refused every start on the 13.10. host.
    /// Its starts run unreserved as before; the next host enforces admission again.
    func hostLacksAdmission() async -> Bool {
        do {
            _ = try await Task.detached(priority: .utility) { try HostStartAdmissionClient().resources() }.value
            return false
        } catch let error as HostAdmissionClientError {
            return error == .unsupported
        } catch {
            return false
        }
    }

    /// After the final await, the adapter calls begin immediately at its actual local startProcess.
    func authorizeTerminalStart(
        _ prepared: CockpitPreparedResourceStart, terminal: any TerminalResourceStartControlling,
    ) throws {
        if prepared.legacyHost {
            try terminal.authorizeLegacyHostStart(kind: prepared.kind)
            return
        }
        if let reservation = prepared.reservation {
            try requireStart(reservation.ticket.request)
        }
        let callbacks = prepared.kind == .local
            ? prepared.reservation.map { HostStartAdmissionClient().runtimeCallbacks(for: $0) } : nil
        try terminal.authorizeResourceStart(
            kind: prepared.kind, ticket: prepared.reservation?.ticket, localCallbacks: callbacks,
        )
    }

    /// The host re-checks its resources at begin; when they changed since the reservation it queues
    /// the same ticket again and spawns nothing. Wait for that ticket's reservation, so the caller
    /// begins exactly this original once more and never starts a second request for it.
    func requeueTerminalStart(
        _ prepared: CockpitPreparedResourceStart, queued ticket: HostStartTicket,
        validate: @MainActor () async throws -> Void,
    ) async throws -> CockpitPreparedResourceStart {
        guard let reservation = prepared.reservation, ticket.request == reservation.ticket.request,
              ticket.token == reservation.ticket.token else { throw CockpitResourceControlError.startUnconfirmed }
        var current = try await Task.detached(priority: .utility) {
            try HostStartAdmissionClient().status(reservation)
        }.value
        try await validate()
        try requireStart(current.ticket.request)
        try updateStart(current)
        if current.ticket.state == .waiting {
            current = try await waitForStart(current, validate: validate)
        }
        guard current.ticket.state == .reserved else { throw CockpitResourceControlError.startUnconfirmed }
        return .init(kind: prepared.kind, reservation: current)
    }

    func settleTerminalStart(_ prepared: CockpitPreparedResourceStart, attempted: Bool) async {
        guard let reservation = prepared.reservation else { return }
        defer { releaseStart(reservation) }
        if !attempted {
            await cancelStart(CockpitResourceStartRecord.key(for: reservation.ticket.request.binding))
            return
        }
        do {
            let current = try await Task.detached(priority: .utility) {
                try HostStartAdmissionClient().status(reservation)
            }.value
            // No finish after an ambiguous begin/open: only its real native owner knows the outcome.
            try updateStart(current, uncertain: current.ticket.state != .finished && current.ticket.state != .cancelled)
            if current.ticket.state == .starting {
                // The host settles its own hosted start shortly after the spawn; read it again then.
                scheduleStartFollowUp(CockpitResourceStartRecord.key(for: reservation.ticket.request.binding))
            }
        } catch {
            try? updateStart(reservation, uncertain: true)
        }
    }

    private func terminalStartBinding(
        _ session: WorkspaceSession, configuration: TerminalLaunchConfiguration,
    ) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let reference = session.persistedReference.map { reference in
            // Titles and repaint timestamps must not change an already waiting action.
            [
                reference.accountID.rawValue.uuidString,
                reference.effectiveHistoryAccountID.rawValue.uuidString,
                reference.projectID.rawValue.uuidString,
                reference.threadID ?? "",
                reference.workingDirectory ?? "",
            ]
        } ?? [session.accountID.rawValue.uuidString, session.projectID.rawValue.uuidString, session.path]
        let configurationData = try JSONSerialization.data(withJSONObject: [
            "executable": configuration.executable.path, "arguments": configuration.arguments,
            "directory": configuration.workingDirectory.path, "environment": configuration.environment,
            "inheritsEnvironment": configuration.inheritsEnvironment,
            "model": session.model, "reasoning": session.reasoning, "reference": reference,
            "permissions": encoder.encode(session.permissions).base64EncodedString(),
            "memory": encoder.encode(session.memory).base64EncodedString(),
        ], options: .sortedKeys)
        // Persist only a binding digest, never environment values or endpoint authentication.
        return "frontend/\(session.id.rawValue)/" + CockpitResourceStartRecord
            .key(for: configurationData.base64EncodedString())
    }
}
