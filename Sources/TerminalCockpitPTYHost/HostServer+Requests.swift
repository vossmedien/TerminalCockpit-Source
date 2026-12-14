import Darwin
import Foundation
import TerminalHostProtocol

extension HostServer {
    func handle(_ frame: HostFrame, from connection: HostConnection) {
        switch frame.kind {
        case .control:
            guard let request = try? frame.decode(HostRequest.self) else {
                respond(HostResponse(error: "malformed request"), to: connection, close: true)
                return
            }
            handle(request, from: connection)
        case .input:
            guard let session = attachedSession(of: connection), session.enqueueInput(frame.payload) else {
                Self.logger.error("terminal input was rejected; no bytes from this frame were queued")
                respond(HostResponse(error: "terminal input unavailable"), to: connection, close: true)
                return
            }
        case .resize:
            if let size = frame.size {
                attachedSession(of: connection)?.resize(columns: size.columns, rows: size.rows)
            }
        case .output, .exit:
            connection.close()
        }
    }

    private func attachedSession(of connection: HostConnection) -> HostSession? {
        guard let session = connection.attachedSession, session.client === connection else {
            return nil
        }
        return session
    }

    private func handle(_ request: HostRequest, from connection: HostConnection) {
        switch request.operation {
        case .open: open(request, from: connection)
        case .reopen: reopen(request, from: connection)
        case .attach: attach(request, from: connection)
        case .signal: signal(request, from: connection)
        case .list: list(connection)
        case .resources, .reserveStart, .startStatus, .beginStart, .finishStart, .cancelStart, .watchStart:
            handleAdmission(request, from: connection)
        }
    }

    /// Hands back a running session under the key, otherwise starts the process.
    private func open(_ request: HostRequest, from connection: HostConnection) {
        guard let key = request.key, !key.isEmpty else {
            respond(HostResponse(error: "missing key"), to: connection, close: true)
            return
        }
        if let session = sessions[key], session.isRunning, !session.isStopping {
            respondWithReplay(of: session, to: connection)
            return
        }
        guard sessions[key]?.isRunning != true else {
            respond(
                HostResponse(error: "session is stopping; reconcile before replacement"),
                to: connection,
                close: true,
            )
            return
        }
        // Legacy existing-only discovery omits launch fields. Do not enqueue that read as work.
        guard request.executable != nil, request.directory != nil else {
            respond(HostResponse(error: "incomplete launch request"), to: connection, close: true)
            return
        }
        var ticket: HostStartTicket?
        do {
            ticket = try beginHostedStart(request, key: key)
            guard ticket?.state == .starting else {
                var response = HostResponse(error: "start waiting for host resources")
                response.startTicket = ticket
                response.resources = resourceSnapshot()
                respond(response, to: connection, close: true)
                return
            }
            try respond(spawn(request, key: key, ticket: ticket), to: connection, close: true)
        } catch {
            if let ticket {
                _ = try? admission.finish(ticket, cancel: false)
                hostedRequests[key] = nil
            }
            respond(HostResponse(error: String(describing: error)), to: connection, close: true)
        }
    }

    private func spawn(_ request: HostRequest, key: String, ticket: HostStartTicket?) throws -> HostResponse {
        retire(key)
        let session = try HostSession.spawn(request, key: key, hostExecutable: hostExecutable)
        sessions[key] = session
        watchExit(of: session)
        // posix_spawn returns before the agent initializes. Retain its startup budget briefly;
        // larger fleets can replace this conservative window with an explicit ready handshake.
        if let ticket {
            hostedStarts[key] = (ticket, Date().addingTimeInterval(admission.limits.startupSettlingSeconds))
        }
        var response = HostResponse()
        response.processIdentifier = session.processIdentifier
        response.reattached = false
        response.offset = 0
        HostServer.logger.notice("started \(key, privacy: .public) pid \(session.processIdentifier, privacy: .public)")
        return response
    }

    private func reopen(_ request: HostRequest, from connection: HostConnection) {
        guard let key = request.key, !key.isEmpty else {
            respond(HostResponse(error: "missing key"), to: connection, close: true)
            return
        }
        guard let session = sessions[key], session.isRunning else {
            var response = HostResponse()
            response.sessionExists = false
            respond(response, to: connection, close: true)
            return
        }
        guard !session.isStopping else {
            respond(HostResponse(error: "session is stopping"), to: connection, close: true)
            return
        }
        respondWithReplay(of: session, to: connection)
    }

    private func respondWithReplay(of session: HostSession, to connection: HostConnection) {
        let replay = session.ring.replay()
        var response = HostResponse()
        response.processIdentifier = session.processIdentifier
        response.reattached = true
        response.sessionExists = true
        response.offset = session.ring.total
        response.replayLength = replay.count
        respond(response, to: connection, close: false)
        connection.send(HostFrame(kind: .output, payload: replay))
        connection.closeWhenFlushed = true
        HostServer.logger.notice("reopened \(session.key, privacy: .public)")
    }

    /// Frees a key for a new process; a process still shutting down keeps running under an
    /// internal name until it exits.
    private func retire(_ key: String) {
        guard let old = sessions[key] else { return }
        if old.isRunning {
            let parked = "\(key)#\(old.processIdentifier)"
            sessions[key] = nil
            sessions[parked] = old
            if let retries = pendingExitChecks.removeValue(forKey: key) {
                pendingExitChecks[parked] = retries
            }
            old.isStopping = true
            old.key = parked
        } else {
            remove(key)
        }
    }

    private func attach(_ request: HostRequest, from connection: HostConnection) {
        guard let key = request.key, let session = sessions[key] else {
            respond(HostResponse(error: "unknown session"), to: connection, close: true)
            return
        }
        // Refused before the session's client or size changes: the tile verified another process.
        guard request.applies(to: session.processIdentifier) else {
            respond(HostResponse(error: "another process"), to: connection, close: true)
            return
        }
        if let previous = session.client, previous !== connection {
            previous.close()
        }
        session.client = connection
        connection.attachedKey = key
        connection.attachedSession = session
        let offset = request.offset ?? 0
        var response = HostResponse()
        response.processIdentifier = session.processIdentifier
        // Later than `offset` when the ring dropped output meanwhile; the client then replays.
        response.offset = session.ring.start(from: offset)
        respond(response, to: connection, close: false)
        let pending = session.ring.bytes(from: offset)
        if !pending.isEmpty {
            connection.send(HostFrame(kind: .output, payload: pending))
        }
        if let columns = request.columns, let rows = request.rows, session.isRunning {
            if offset > 0 {
                // A reattached program keeps its size; nudging it makes it redraw the screen.
                session.resize(columns: columns, rows: max(1, rows - 1))
            }
            session.resize(columns: columns, rows: rows)
        }
        if let status = session.exitStatus {
            connection.send(.exit(status: status))
            connection.closeWhenFlushed = true
        }
        HostServer.logger.notice("attached \(key, privacy: .public) from \(offset, privacy: .public)")
    }

    private func signal(_ request: HostRequest, from connection: HostConnection) {
        guard let key = request.key, let session = sessions[key], let value = request.signal else {
            respond(HostResponse(error: "unknown session"), to: connection, close: true)
            return
        }
        guard request.applies(to: session.processIdentifier) else {
            respond(HostResponse(error: "another process"), to: connection, close: true)
            return
        }
        if [SIGTERM, SIGKILL, SIGHUP].contains(value) {
            session.isStopping = true
        }
        session.signal(value)
        var response = HostResponse()
        response.processIdentifier = session.processIdentifier
        respond(response, to: connection, close: true)
    }

    private func list(_ connection: HostConnection) {
        var response = HostResponse()
        response.sessions = sessions.values.filter(\.isRunning).map {
            HostSessionInfo(
                key: $0.key, processIdentifier: $0.processIdentifier,
                attached: $0.client != nil, outputBytes: $0.ring.total,
            )
        }.sorted { $0.key < $1.key }
        respond(response, to: connection, close: true)
    }

    func respond(_ response: HostResponse, to connection: HostConnection, close: Bool) {
        guard let frame = try? HostFrame.control(response) else {
            connection.close()
            return
        }
        connection.send(frame)
        if close {
            connection.closeWhenFlushed = true
        }
    }
}
