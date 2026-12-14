import Darwin
import Foundation
import TerminalHostProtocol

public enum HostAdmissionClientError: Error, Equatable {
    case unavailable, unsupported, identityChanged, invalidResponse
    case rejected(String)

    /// The exact pre-spawn waiting answer. Keeps other admission refusals terminal.
    public static var startWaiting: Self {
        .rejected("local spawn not admitted: waiting")
    }
}

public struct HostAdmissionStatus: Sendable {
    public let peerIdentity: HostPeerIdentity
    public let hostGeneration: UUID
    public let resources: HostResourceSnapshot
    public let limits: HostStartLimits
}

public struct HostStartReservation: Codable, Equatable, Sendable {
    public let peerIdentity: HostPeerIdentity
    public let ticket: HostStartTicket
}

/// Uses the existing host owner; discovery never starts either a host or an agent.
/// Run socket operations off the main actor. Unknown outcomes require status/reconciliation,
/// never a second reserve with a new request identity or a local fallback spawn.
public struct HostStartAdmissionClient: Sendable {
    public let paths: HostPaths
    public let timeout: TimeInterval

    public init(paths: HostPaths = .standard, timeout: TimeInterval = 2) {
        self.paths = paths
        self.timeout = timeout
    }

    public func resources() throws -> HostAdmissionStatus {
        let (response, peer) = try exchange(HostRequest(operation: .resources))
        guard let generation = response.hostGeneration, let resources = response.resources,
              let limits = response.startLimits else { throw HostAdmissionClientError.invalidResponse }
        return HostAdmissionStatus(peerIdentity: peer, hostGeneration: generation, resources: resources, limits: limits)
    }

    public func reserve(_ start: HostStartRequest) throws -> HostStartReservation {
        let status = try resources()
        var request = HostRequest(operation: .reserveStart)
        request.startRequest = start
        request.expectedHostGeneration = status.hostGeneration
        let (response, peer) = try exchange(request, expected: status.peerIdentity)
        guard let ticket = response.startTicket, ticket.request == start,
              ticket.hostGeneration == status.hostGeneration else { throw HostAdmissionClientError.invalidResponse }
        return HostStartReservation(peerIdentity: peer, ticket: ticket)
    }

    public func status(_ reservation: HostStartReservation) throws -> HostStartReservation {
        try control(.startStatus, reservation)
    }

    /// Call once, immediately before the actual spawn, after all suspending preparation.
    /// Only the returned `starting` acknowledgement authorizes that one spawn.
    public func begin(_ reservation: HostStartReservation) throws -> HostStartReservation {
        try control(.beginStart, reservation)
    }

    /// A known success/failure, or an identity-checked reconciliation, releases the startup slot.
    public func finish(_ reservation: HostStartReservation) throws -> HostStartReservation {
        try control(.finishStart, reservation)
    }

    /// Before begin this releases the slot. After begin it remains unknown until reconciled.
    public func cancel(_ reservation: HostStartReservation) throws -> HostStartReservation {
        try control(.cancelStart, reservation)
    }

    private func control(
        _ operation: HostRequest.Operation,
        _ reservation: HostStartReservation,
    ) throws -> HostStartReservation {
        var request = HostRequest(operation: operation)
        request.startTicket = reservation.ticket
        let (response, peer) = try exchange(request, expected: reservation.peerIdentity)
        return try Self.validatedReservation(response, peer: peer, original: reservation)
    }

    static func validatedReservation(
        _ response: HostResponse, peer: HostPeerIdentity, original: HostStartReservation,
    ) throws -> HostStartReservation {
        guard let ticket = response.startTicket, ticket.request == original.ticket.request,
              ticket.token == original.ticket.token, ticket.hostGeneration == original.ticket.hostGeneration,
              response.hostGeneration == ticket.hostGeneration else { throw HostAdmissionClientError.identityChanged }
        return HostStartReservation(peerIdentity: peer, ticket: ticket)
    }

    func connect(expected: HostPeerIdentity? = nil) throws -> (Int32, HostPeerIdentity) {
        guard let socket = try HostDiscovery.connectIfPresent(paths: paths, timeout: timeout) else {
            throw HostAdmissionClientError.unavailable
        }
        do {
            let peer = try HostSocket.peerIdentity(socket)
            guard expected == nil || expected == peer else { throw HostAdmissionClientError.identityChanged }
            return (socket, peer)
        } catch { close(socket); throw error }
    }

    func exchange(
        _ request: HostRequest,
        expected: HostPeerIdentity? = nil,
    ) throws -> (HostResponse, HostPeerIdentity) {
        let (socket, peer) = try connect(expected: expected)
        defer { close(socket) }
        try HostSocket.writeAll(socket, HostFrame.control(request).encoded)
        var decoder = HostFrameDecoder()
        let response = try Self.read(socket, decoder: &decoder, peer: peer)
        return (response, peer)
    }

    static func read(_ socket: Int32, decoder: inout HostFrameDecoder, peer: HostPeerIdentity) throws -> HostResponse {
        let frame = try HostSocket.readFrame(socket, decoder: &decoder)
        guard frame.kind == .control, peer.isCurrent else { throw HostAdmissionClientError.identityChanged }
        let response = try frame.decode(HostResponse.self)
        // Another protocol version is no proof of an old host: it must not bypass admission.
        guard response.version == HostResponse.protocolVersion else { throw HostAdmissionClientError.invalidResponse }
        guard response.capabilities?.contains("host-start-admission-v1") == true else {
            throw HostAdmissionClientError.unsupported
        }
        if let error = response.error {
            throw HostAdmissionClientError.rejected(error)
        }
        return response
    }
}
