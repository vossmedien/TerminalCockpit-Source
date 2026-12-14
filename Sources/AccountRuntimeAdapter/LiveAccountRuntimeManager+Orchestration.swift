import CodexRuntime
import CoreDomain
import Foundation

public extension LiveAccountRuntimeManager {
    /// Resolves an existing, officially authenticated account profile without copying credentials.
    func orchestrationProfile(for id: AccountID) throws -> CodexRuntimeProfile {
        guard let profile = profiles[id] else { throw LiveAccountRuntimeError.profileUnavailable }
        return runtimeProfile(for: profile.location)
    }

    /// Captures storage and the observed native principal in one actor turn. Authentication
    /// never changes the history location; the actual terminal backend must match this principal.
    func orchestrationBinding(for id: AccountID) async throws
        -> (profile: CodexRuntimeProfile, providerAccountID: String?) {
        guard let profile = profiles[id] else { throw LiveAccountRuntimeError.profileUnavailable }
        let providerAccountID: String?
        switch profile.status {
        case let .signedIn(identity):
            providerAccountID = identity.providerAccountID
            if identity.authenticationType == "chatgpt" {
                guard let providerAccountID,
                      !providerAccountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { throw LiveAccountRuntimeError.profileUnavailable }
            }
        case .providerManaged:
            providerAccountID = nil
        case .reauthenticationRequired, .unavailable:
            throw LiveAccountRuntimeError.profileUnavailable
        }
        var runtime = runtimeProfile(for: profile.location)
        runtime.extraArguments = await commands.cockpitToolArguments(accountID: id)
        guard profiles[id] == profile else { throw LiveAccountRuntimeError.profileUnavailable }
        return (runtime, providerAccountID)
    }
}
