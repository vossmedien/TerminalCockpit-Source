import Foundation

/// A loaded writer may retain a terminal provider error after its turn ended. Rejoining it
/// uses no overrides; the native resume response still has to pass validateAttachment.
enum SessionRestoreLoadedAttachment {
    static func require(
        ownedServer: Bool, matchingRuntime: Bool, matchingDirectory: Bool, status: String?,
    ) throws {
        guard ownedServer else { throw Failure.serverOwnership }
        guard matchingRuntime else { throw Failure.runtimeIdentity }
        guard matchingDirectory else { throw Failure.workingDirectory }
        switch status {
        case "idle", "active", "systemError": break
        default: throw Failure.threadStatus
        }
    }

    /// Fixed phase codes identify the failed boundary without exporting paths or account data.
    enum Failure: String, LocalizedError {
        case serverOwnership = "NATIVE_RESTORE_LOADED_SERVER"
        case runtimeIdentity = "NATIVE_RESTORE_LOADED_RUNTIME"
        case workingDirectory = "NATIVE_RESTORE_LOADED_CWD"
        case threadStatus = "NATIVE_RESTORE_LOADED_STATUS"

        var errorDescription: String? {
            rawValue
        }
    }
}
