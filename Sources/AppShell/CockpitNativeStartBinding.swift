import CoreDomain
import Foundation

/// RM02's public binding is account/scope/attemptUUID/attemptNumber; the scope survives runtime replacement.
struct CockpitNativeStartBinding: Equatable, Sendable {
    let sessionID: SessionID?
    let scope: String

    init(accountID: AccountID, binding: String) throws {
        let parts = binding.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, UUID(uuidString: String(parts[0])) == accountID.rawValue,
              UUID(uuidString: String(parts[2])) != nil, !parts[3].isEmpty,
              parts[3].utf8.allSatisfy({ (48 ... 57).contains($0) }), UInt64(parts[3]) != nil else {
            throw CockpitResourceControlError.bindingChanged
        }
        if let id = UUID(uuidString: String(parts[1])) {
            sessionID = SessionID(rawValue: id)
            // An account switch must not bypass this session's unresolved original backend request.
            scope = "backend/session/\(id.uuidString)"
        } else if parts[1] == "coordinator" || parts[1] == "claude-coordinator" {
            sessionID = nil
            scope = "backend/\(accountID.rawValue.uuidString)/\(parts[1])"
        } else {
            throw CockpitResourceControlError.bindingChanged
        }
    }
}

/// The actual spawn callback runs outside MainActor; a Stop revokes this same original action synchronously.
final class CockpitResourceStartCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.withLock { cancelled = true }
    }

    func validate() throws {
        try lock.withLock {
            if cancelled {
                throw CancellationError()
            }
        }
    }
}
