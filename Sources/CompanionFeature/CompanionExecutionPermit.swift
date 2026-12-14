import CompanionAPI
import Foundation
import Synchronization

private final class CompanionExecutionPermitScope: Sendable {
    private let active = Mutex(true)

    func requireActive() throws {
        guard active.withLock({ $0 }) else { throw CompanionEnvelopeFailure.invalidIdentity }
    }

    func invalidate() {
        active.withLock { $0 = false }
    }
}

/// An immutable, transient binding to the original authenticated wire payload. Executors retain
/// this value across awaits and queued work, and validate it immediately before each effect.
public struct CompanionExecutionPermit: Sendable {
    public let authentication: CompanionPayloadAuthentication
    private let validateCurrent: @Sendable () throws -> Void
    private let validateAdmitted: @Sendable () throws -> Void
    private let scope: CompanionExecutionPermitScope

    fileprivate init(
        authentication: CompanionPayloadAuthentication,
        validate: @escaping @Sendable () throws -> Void,
        validateAdmitted: @escaping @Sendable () throws -> Void,
        scope: CompanionExecutionPermitScope = .init(),
    ) {
        self.authentication = authentication
        validateCurrent = validate
        self.validateAdmitted = validateAdmitted
        self.scope = scope
    }

    public func validate() throws {
        try validateCurrent()
    }

    /// The wire request was already admitted while it was fresh. A running executor may retain
    /// its exact authentication across awaits, but must still re-check current pair authority.
    /// This value is transient and is never restored after restart.
    public func validateAfterAdmission() throws {
        try scope.requireActive()
        try validateAdmitted()
    }

    /// Creates the one exact-auth scope held by a bound native instruction receipt.
    /// It is transient and its owner must invalidate it on every terminal receipt path.
    public func retainForNativeInstruction(afterAdmission: Bool = false) throws -> Self {
        if afterAdmission {
            try validateAfterAdmission()
        } else {
            try validate()
        }
        let retainedScope = CompanionExecutionPermitScope()
        let authorize = validateAdmitted
        return .init(authentication: authentication, validate: {
            try retainedScope.requireActive()
            try authorize()
        }, validateAdmitted: authorize, scope: retainedScope)
    }

    public func invalidate() {
        scope.invalidate()
    }
}

/// Injected by the real confirmed-pair composition, never inferred from a command or a journal.
/// The transient map is not restored after restart; unfinished receipts retain uncertain outcomes.
@MainActor
public final class CompanionBridgeProtection {
    private let authorize: @Sendable (CompanionPayloadAuthentication) throws -> Void
    private let revokeAuthority: @Sendable () throws -> Void
    private let clock: @Sendable () -> Date
    private var permits: [String: CompanionExecutionPermit] = [:]

    public init(
        authorize: @escaping @Sendable (CompanionPayloadAuthentication) throws -> Void,
        revoke: @escaping @Sendable () throws -> Void,
        clock: @escaping @Sendable () -> Date = { Date() },
    ) {
        self.authorize = authorize
        revokeAuthority = revoke
        self.clock = clock
    }

    func validate(_ authentication: CompanionPayloadAuthentication?, expiresAt: Date) throws {
        guard let authentication, authentication.requestID != nil, authentication.authorityGeneration != nil,
              expiresAt.timeIntervalSince1970.isFinite, clock() <= expiresAt else {
            throw CompanionEnvelopeFailure.invalidIdentity
        }
        try authorize(authentication)
    }

    func bind(_ authentication: CompanionPayloadAuthentication?, kind: CompanionItemKind, expiresAt: Date) {
        guard let authentication, let id = authentication.requestID else { return }
        let authorize = authorize
        let clock = clock
        permits[key(kind, id)] = .init(authentication: authentication) {
            guard clock() <= expiresAt else { throw CompanionEnvelopeFailure.invalidIdentity }
            try authorize(authentication)
        } validateAdmitted: {
            try authorize(authentication)
        }
    }

    public func permit(kind: CompanionItemKind, id: UUID) -> CompanionExecutionPermit? {
        permits[key(kind, id)]
    }

    func release(kind: CompanionItemKind, id: UUID) {
        permits.removeValue(forKey: key(kind, id))?.invalidate()
    }

    private func key(_ kind: CompanionItemKind, _ id: UUID) -> String {
        "\(kind.rawValue).\(id.uuidString)"
    }

    func revoke() throws {
        permits.removeAll(); try revokeAuthority()
    }
}
