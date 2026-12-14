import Foundation
import PerformanceSupport
import TerminalHostProtocol

extension HostServer {
    static let admissionCapability = "host-start-admission-v1"

    func resourceSnapshot(refresh: Bool = false) -> HostResourceSnapshot {
        if let resourceReading {
            return resourceReading()
        }
        let sample = refresh ? memorySignals.refreshedSnapshot() : memorySignals.snapshot()
        return HostResourceSnapshot(
            capturedAt: sample.capturedAt, pressureObservedAt: sample.pressureObservedAt,
            pressure: HostMemoryPressure(rawValue: sample.pressure.rawValue) ?? .unknown,
            physicalMemoryBytes: sample.physicalMemoryBytes, availableMemoryBytes: sample.availableMemoryBytes,
            compressedBytes: sample.compressedBytes, swapUsedBytes: sample.swapUsedBytes,
        )
    }

    func handleAdmission(_ request: HostRequest, from connection: HostConnection) {
        var response = HostResponse()
        response.capabilities = [Self.admissionCapability]
        response.hostGeneration = admission.generation
        let resources = resourceSnapshot(refresh: true)
        response.resources = resources
        response.startLimits = admission.limits
        do {
            if request.operation == .reserveStart {
                guard request.expectedHostGeneration == admission.generation, let start = request.startRequest else {
                    throw AdmissionError.identityChanged
                }
                response.startTicket = try admission.reserve(start, resources: resources)
            } else if request.operation != .resources {
                guard let ticket = request.startTicket else { throw AdmissionError.invalidRequest }
                switch request.operation {
                case .beginStart:
                    response.startTicket = try admission.begin(ticket, resources: resources)
                case .cancelStart, .finishStart:
                    response.startTicket = try endStart(ticket, cancel: request.operation == .cancelStart)
                    needsAdmissionMaintenance = true
                default:
                    admission.advance(resources: resources)
                    response.startTicket = try admission.status(ticket)
                }
                if request.operation == .watchStart {
                    startWatchers[connection.descriptor] = response.startTicket
                }
            }
        } catch {
            response.error = String(describing: error)
        }
        respond(response, to: connection, close: request.operation != .watchStart || response.error != nil)
    }

    private func endStart(_ ticket: HostStartTicket, cancel: Bool) throws -> HostStartTicket {
        // Only the host can finish its own PTY startup window; another client cannot bypass it.
        if !cancel, hostedStarts.values.contains(where: { $0.ticket.token == ticket.token }) {
            return try admission.status(ticket)
        }
        return try admission.finish(ticket, cancel: cancel)
    }

    func beginHostedStart(_ request: HostRequest, key: String) throws -> HostStartTicket {
        let resources = resourceSnapshot(refresh: true)
        let cached = request.startRequest == nil && request.startTicket == nil ? hostedRequests[key] : nil
        var start = request.startRequest ?? request.startTicket?.request ?? cached
            ?? HostStartRequest(binding: "hosted:" + key, intent: .automatic)
        let reserved: HostStartTicket
        if let ticket = request.startTicket {
            guard ticket.request == start else { throw AdmissionError.identityChanged }
            reserved = try admission.status(ticket)
        } else {
            do {
                reserved = try admission.reserve(start, resources: resources)
            } catch AdmissionError.invalidRequest where cached != nil {
                // A remembered request the ledger no longer holds is past its admission window and
                // never got a ticket, so no spawn exists for it; a fresh request replaces it (reopen
                // of a long-quiet tile answered invalidRequest, 19.10.).
                start = HostStartRequest(binding: "hosted:" + key, intent: start.intent)
                reserved = try admission.reserve(start, resources: resources)
            }
        }
        hostedRequests[key] = [.finished, .cancelled].contains(reserved.state) ? nil : start
        guard reserved.state == .reserved else { return reserved }
        return try admission.begin(reserved, resources: resources)
    }

    func maintainAdmission() {
        let resources = resourceSnapshot()
        for (key, start) in hostedStarts where sessions[key]?.isRunning != true || Date() >= start.readyAt {
            _ = try? admission.finish(start.ticket, cancel: false)
            hostedStarts[key] = nil
            hostedRequests[key] = nil
        }
        admission.advance(resources: resources)
        for connection in connections {
            guard let last = startWatchers[connection.descriptor] else { continue }
            guard !connection.isClosed else {
                startWatchers[connection.descriptor] = nil
                continue
            }
            // A stalled observer must not turn resource updates into an unbounded output queue.
            guard !connection.isBackedUp else { connection.close(); continue }
            guard let ticket = try? admission.status(last), ticket != last else { continue }
            var response = HostResponse()
            response.capabilities = [Self.admissionCapability]
            response.hostGeneration = admission.generation
            response.resources = resources
            response.startTicket = ticket
            startWatchers[connection.descriptor] = ticket
            respond(response, to: connection, close: [.finished, .cancelled, .unknown].contains(ticket.state))
        }
        let live = Set(connections.filter { !$0.isClosed }.map(\.descriptor))
        startWatchers = startWatchers.filter { live.contains($0.key) }
        dropClosedConnections()
    }
}
