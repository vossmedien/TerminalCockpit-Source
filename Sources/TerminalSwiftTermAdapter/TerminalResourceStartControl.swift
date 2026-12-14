import Foundation
import TerminalAPI
import TerminalHostProtocol

public enum TerminalResourceStartKind: Equatable, Sendable {
    case reattach, hosted, local
    /// The host of another Mac admits its own starts (ADR 0063); this Mac reserves nothing for it.
    case remote
}

/// AppShell prepares admission asynchronously; the adapter consumes it at the actual spawn.
@MainActor
public protocol TerminalResourceStartControlling: AnyObject {
    func requireResourceStartControl()
    func resourceStartKind(_ configuration: TerminalLaunchConfiguration) async throws -> TerminalResourceStartKind
    func authorizeResourceStart(
        kind: TerminalResourceStartKind, ticket: HostStartTicket?,
        localCallbacks: (begin: @Sendable () throws -> Void, finish: @Sendable () throws -> Void)?,
    ) throws
    /// Only for a host without start admission; it starts as before admission existed.
    func authorizeLegacyHostStart(kind: TerminalResourceStartKind) throws
    func clearResourceStartAuthorization()
    /// Call right after `start`: returns once a remote tile's background attach reached its process and
    /// throws what `start` threw while that ran synchronously. At once for every other start.
    func finishStart() async throws
}

public extension TerminalResourceStartControlling {
    func finishStart() async throws {}
}

struct TerminalResourceStartAuthorization {
    let kind: TerminalResourceStartKind
    let ticket: HostStartTicket?
    let localCallbacks: (begin: @Sendable () throws -> Void, finish: @Sendable () throws -> Void)?
}

extension SwiftTermSession: TerminalResourceStartControlling {
    public func requireResourceStartControl() {
        requiresResourceStartControl = true
    }

    public func resourceStartKind(
        _ configuration: TerminalLaunchConfiguration,
    ) async throws -> TerminalResourceStartKind {
        guard let persistence = configuration.persistence else { return .local }
        if let remote = persistence.remote {
            try await expectRemoteReattach(key: persistence.key, remote: remote)
            return .remote
        }
        guard let host else {
            if persistence.creationPolicy == .requireExistingProcess {
                throw HostClientError.unavailable
            }
            return .local
        }
        if !isRunning {
            let existing = try await Task.detached(priority: .utility) {
                try host.sessionsIfPresent()?.contains { $0.key == persistence.key } ?? false
            }.value
            if existing {
                return .reattach
            }
        }
        switch persistence.creationPolicy {
        case .allowNewProcess: return .hosted
        case .existingProcessOnly: return .local
        case .requireExistingProcess: throw HostClientError.unavailable
        }
    }

    /// Before a background attach answers, the start's caller asks `didReattach`: whether a restored
    /// tile's work went on there. An unreachable host still fails the start here.
    private func expectRemoteReattach(key: String, remote: TerminalRemoteHost) async throws {
        remoteReattachExpected = false
        guard !isRunning, let host = host?.remote(socketDirectory: remote.socketDirectory),
              host.attachesInBackground else { return }
        remoteReattachExpected = try await Task.detached(priority: .userInitiated) {
            try host.sessions().contains { $0.key == key }
        }.value
    }

    public func finishStart() async throws {
        guard let remoteAttach else {
            defer { remoteStartFailure = nil }
            if let remoteStartFailure {
                throw remoteStartFailure
            }
            return
        }
        try await withCheckedThrowingContinuation { remoteAttach.waiters.append($0) }
    }

    public func authorizeResourceStart(
        kind: TerminalResourceStartKind, ticket: HostStartTicket?,
        localCallbacks: (begin: @Sendable () throws -> Void, finish: @Sendable () throws -> Void)?,
    ) throws {
        switch kind {
        case .reattach, .remote:
            guard ticket == nil, localCallbacks == nil else {
                throw HostClientError.rejected("unexpected attach admission")
            }
        case .hosted:
            guard ticket?.state == .reserved else { throw HostClientError.rejected("host start is not reserved") }
        case .local:
            guard ticket?.state == .reserved, localCallbacks != nil else {
                throw HostClientError.rejected("local start is not reserved")
            }
        }
        resourceStartAuthorization = .init(kind: kind, ticket: ticket, localCallbacks: localCallbacks)
    }

    public func authorizeLegacyHostStart(kind: TerminalResourceStartKind) throws {
        guard kind != .reattach, kind != .remote else {
            throw HostClientError.rejected("unexpected attach admission")
        }
        resourceStartAuthorization = .init(kind: kind, ticket: nil, localCallbacks: nil)
    }

    public func clearResourceStartAuthorization() {
        resourceStartAuthorization = nil
        remoteStartFailure = nil
    }
}

public extension TerminalHostClient {
    /// Only the existing management-helper launch path; no agent or terminal session is created.
    func prepareResourceManagement() throws {
        _ = try exchange(HostRequest(operation: .list), launching: true)
    }
}
