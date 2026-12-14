import Darwin
import Dispatch
import Foundation
import OSLog
import TerminalHostProtocol

extension HostServer {
    static func timespec(milliseconds: Int32) -> Darwin.timespec {
        Darwin.timespec(tv_sec: Int(milliseconds / 1000), tv_nsec: Int(milliseconds % 1000) * 1_000_000)
    }

    static func timespec(seconds: TimeInterval) -> Darwin.timespec {
        let clamped = min(max(0.001, seconds), 86400)
        let totalNanoseconds = max(1_000_000, Int64((clamped * 1_000_000_000).rounded(.up)))
        return Darwin.timespec(
            tv_sec: Int(totalNanoseconds / 1_000_000_000),
            tv_nsec: Int(totalNanoseconds % 1_000_000_000),
        )
    }

    func canService(_ connection: HostConnection) -> Bool {
        guard !connection.isClosed, !connection.closeWhenFlushed else { return false }
        if let session = connection.attachedSession, session.client === connection {
            return session.pendingInputCount == 0 || session.inputFailed
        }
        return true
    }

    func canReceive(_ connection: HostConnection) -> Bool {
        !connection.readEnded && connection.bufferedCount < HostConnection.bufferedLimit && canService(connection)
    }

    func shouldPollOutput(_ connection: HostConnection) -> Bool {
        connection.pendingCount > 0 && (!connection.readEnded || connection.closeWhenFlushed)
    }

    func syncEventLoop() {
        let connectionEntries = connections.compactMap { connection -> HostEventLoop.DescriptorEntry? in
            guard !connection.isClosed else { return nil }
            var interest: HostEventLoop.FilterInterest = []
            if canReceive(connection) {
                interest.insert(.read)
            }
            if shouldPollOutput(connection) {
                interest.insert(.write)
            }
            return HostEventLoop.DescriptorEntry(
                descriptor: connection.descriptor,
                token: ObjectIdentifier(connection),
                interest: interest,
            )
        }
        eventLoop.syncConnections(connectionEntries)
        let terminalEntries = sessions.values.compactMap { session -> HostEventLoop.DescriptorEntry? in
            guard !session.primaryClosed else { return nil }
            var interest: HostEventLoop.FilterInterest = []
            if session.isRunning {
                if !(session.client?.isBackedUp ?? false) {
                    interest.insert(.read)
                }
                if session.wantsInputWrite {
                    interest.insert(.write)
                }
            }
            return HostEventLoop.DescriptorEntry(
                descriptor: session.primary,
                token: ObjectIdentifier(session),
                interest: interest,
            )
        }
        eventLoop.syncTerminals(terminalEntries)
    }

    func dispatch(_ batch: HostEventLoop.EventBatch) {
        if batch.listenerReadable {
            acceptClients()
        }
        serviceClients(batch.connectionEvents)
        servicePendingConnections()
        serviceTerminals(batch.terminalEvents)
        servicePendingConnections()
        serviceProcessExits(batch.exitedPIDs)
        dropClosedConnections()
    }

    func serviceClients(_ eventsByDescriptor: [Int32: HostEventLoop.DescriptorEvent]) {
        guard !eventsByDescriptor.isEmpty else { return }
        for connection in connections {
            guard !connection.isClosed, let events = eventsByDescriptor[connection.descriptor] else { continue }
            handleConnectionEvents(events, for: connection)
        }
    }

    func handleConnectionEvents(_ events: HostEventLoop.DescriptorEvent, for connection: HostConnection) {
        if events.error {
            connection.close()
            return
        }
        if events.eof, !connection.readEnded {
            connection.receive()
        }
        if events.writable || (connection.closeWhenFlushed && events.eof) {
            let pending = connection.pendingCount
            connection.flush()
            if connection.closeWhenFlushed, events.eof, !connection.isClosed, connection.pendingCount == pending {
                connection.close()
            }
        }
        if events.readable, canReceive(connection) {
            connection.receive()
        }
        if events.eof, connection.readEnded, connection.bufferedCount == 0, !connection.closeWhenFlushed {
            connection.close()
        }
    }

    func servicePendingConnections() {
        for connection in connections where connection.needsService && canService(connection) {
            service(connection)
        }
    }

    func service(_ connection: HostConnection) {
        do {
            for _ in 0 ..< 32 {
                guard canService(connection) else { return }
                guard let frame = try connection.decoder.next() else {
                    connection.needsService = false
                    if connection.readEnded {
                        if connection.bufferedCount > 0 {
                            Self.logger.error("client ended with an incomplete frame")
                        }
                        connection.close()
                    }
                    return
                }
                connection.didDecode(frame)
                handle(frame, from: connection)
            }
            connection.needsService = true
        } catch {
            Self.logger.error("client frame decode failed")
            connection.close()
        }
    }

    func serviceTerminals(_ eventsByDescriptor: [Int32: HostEventLoop.DescriptorEvent]) {
        guard !eventsByDescriptor.isEmpty else { return }
        for session in sessions.values where !session.primaryClosed {
            guard let events = eventsByDescriptor[session.primary] else { continue }
            if events.writable, !session.flushInput() {
                Self.logger
                    .error("terminal input failed; remaining bytes \(session.pendingInputCount, privacy: .public)")
                session.client?.close()
            }
            if events.readable || events.eof || events.error {
                forwardOutput(of: session)
            }
        }
    }

    func serviceProcessExits(_ exitedPIDs: [pid_t]) {
        var newlyQueued: Set<String> = []
        for pid in exitedPIDs {
            if let session = sessions.values.first(where: { $0.processIdentifier == pid }), !collectExit(of: session) {
                pendingExitChecks[session.key] = 0
                newlyQueued.insert(session.key)
            }
        }
        guard !pendingExitChecks.isEmpty else { return }
        for (key, attempts) in pendingExitChecks {
            if newlyQueued.contains(key) {
                continue
            }
            guard let session = sessions[key] else {
                pendingExitChecks[key] = nil
                continue
            }
            if collectExit(of: session) {
                continue
            }
            if attempts + 1 >= Self.maxPendingExitRetries {
                pendingExitChecks[key] = nil
                if kill(session.processIdentifier, 0) == 0 {
                    watchExit(of: session)
                } else {
                    _ = collectExit(of: session)
                }
            } else {
                pendingExitChecks[key] = attempts + 1
            }
        }
    }

    func dropClosedConnections() {
        for connection in connections where connection.isClosed {
            eventLoop.forgetConnection(connection.descriptor)
            startWatchers[connection.descriptor] = nil
            guard let session = connection.attachedSession, session.client === connection else {
                continue
            }
            session.client = nil
            connection.attachedSession = nil
            Self.logger.notice("detached \(session.key, privacy: .public)")
        }
        connections.removeAll { $0.isClosed }
    }

    func maintainIfDue(now: Date) {
        if !exitedAt.isEmpty {
            for (key, date) in exitedAt where now.timeIntervalSince(date) >= Self.exitedRetention {
                remove(key)
            }
        }
        let hasAdmissionWork = !startWatchers.isEmpty || !hostedStarts.isEmpty || admission.hasOutstandingStarts
        let uptime = DispatchTime.now().uptimeNanoseconds
        if needsAdmissionMaintenance || (hasAdmissionWork && uptime >= nextMaintenanceAt) {
            needsAdmissionMaintenance = false
            nextMaintenanceAt = uptime + Self.maintenanceIntervalNanoseconds
            maintainAdmission()
        }
        updateIdleState(now: now)
    }

    func updateIdleState(now: Date) {
        let idleNow = sessions.isEmpty && connections.isEmpty && !admission.hasOutstandingStarts
        guard idleNow else {
            isIdle = false
            idleSince = now
            return
        }
        if !isIdle {
            isIdle = true
            idleSince = now
        }
    }
}
