import Darwin
import Foundation
import TerminalHostProtocol

public extension TerminalHostClient {
    /// Reads an existing inventory without starting a host. Nil means HostDiscovery proved that
    /// no retained host exists; an unreachable or invalid host remains an error.
    func sessionsIfPresent() throws -> [HostSessionInfo]? {
        guard let socket = try HostDiscovery.connectIfPresent(paths: paths, timeout: timeout) else { return nil }
        defer { close(socket) }
        return try exchange(HostRequest(operation: .list), on: socket).0.sessions ?? []
    }

    /// Reads an existing session and replay without launching a host or a process.
    func reopen(key: String) throws -> OpenResult? {
        guard let socket = try HostDiscovery.connectIfPresent(paths: paths, timeout: timeout) else { return nil }
        let response: HostResponse
        let body: ReplayBody
        do {
            (response, body) = try exchange(
                HostRequest(operation: .reopen, key: key), owning: socket, deferringReplay: defersReplay,
            )
        } catch HostClientError.rejected("malformed request") {
            // Legacy hosts have no `reopen`, but their `open` hands back an existing running
            // session before inspecting launch fields. Omitting both executable and directory
            // makes HostSession.spawn reject an absent key before it can launch a process.
            return try reopenFromLegacyHost(key: key)
        }
        guard let exists = response.sessionExists else { throw HostClientError.rejected("missing reopen result") }
        guard exists else {
            guard response.processIdentifier == nil, response.replayLength == nil else {
                throw HostClientError.rejected("contradictory reopen result")
            }
            return nil
        }
        let replayLength = body.pending?.length ?? body.bytes.count
        guard let pid = response.processIdentifier, pid > 0, response.reattached == true,
              let offset = response.offset, response.replayLength == replayLength else {
            throw HostClientError.rejected("incomplete reopen result")
        }
        return OpenResult(
            processIdentifier: pid, reattached: true, offset: offset, replay: body.bytes, pendingReplay: body.pending,
        )
    }

    private func reopenFromLegacyHost(key: String) throws -> OpenResult? {
        guard let socket = try HostDiscovery.connectIfPresent(paths: paths, timeout: timeout) else { return nil }
        defer { close(socket) }
        let (response, _) = try exchange(HostRequest(operation: .list), on: socket)
        guard let sessions = response.sessions,
              sessions.allSatisfy({ $0.processIdentifier > 0 && !$0.key.isEmpty }),
              Set(sessions.map(\.key)).count == sessions.count else {
            throw HostClientError.rejected("incomplete legacy session inventory")
        }
        guard !sessions.contains(where: { $0.key.hasPrefix(key + "#") }) else {
            throw HostClientError.existingSessionLookupUnsupported
        }
        guard let original = sessions.first(where: { $0.key == key }) else { return nil }
        guard let replaySocket = try HostDiscovery.connectIfPresent(paths: paths, timeout: timeout) else {
            throw HostClientError.unavailable
        }
        defer { close(replaySocket) }
        let (opened, replay) = try exchange(HostRequest(operation: .open, key: key), on: replaySocket)
        guard opened.reattached == true, opened.processIdentifier == original.processIdentifier,
              let offset = opened.offset, opened.replayLength == replay.count else {
            throw HostClientError.existingSessionLookupUnsupported
        }
        return OpenResult(
            processIdentifier: original.processIdentifier, reattached: true, offset: offset, replay: replay,
        )
    }
}
