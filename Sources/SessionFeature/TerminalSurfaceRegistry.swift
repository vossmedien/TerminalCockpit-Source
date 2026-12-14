import CoreDomain
import Foundation
import Observation

/// Grants one interactive renderer lease per session so a TUI cannot be steered twice.
@MainActor
@Observable
public final class TerminalSurfaceRegistry {
    private var owners = [SessionID: UUID]()

    public init() {}

    public func acquire(sessionID: SessionID, ownerID: UUID) -> Bool {
        if let currentOwner = owners[sessionID] {
            return currentOwner == ownerID
        }
        owners[sessionID] = ownerID
        return true
    }

    public func release(sessionID: SessionID, ownerID: UUID) {
        guard owners[sessionID] == ownerID else { return }
        owners.removeValue(forKey: sessionID)
    }

    @discardableResult
    public func transfer(sessionID: SessionID, to ownerID: UUID) -> UUID? {
        owners.updateValue(ownerID, forKey: sessionID)
    }

    public func owner(of sessionID: SessionID) -> UUID? {
        owners[sessionID]
    }

    public func isOwned(sessionID: SessionID, by ownerID: UUID) -> Bool {
        owners[sessionID] == ownerID
    }

    public func isInteractive(sessionID: SessionID) -> Bool {
        owners[sessionID] != nil
    }
}
