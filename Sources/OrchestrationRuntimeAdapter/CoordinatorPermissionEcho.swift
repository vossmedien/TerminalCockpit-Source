import CodexAppServerProtocol
import CoreDomain
import Foundation

enum CoordinatorPermissionEcho {
    static func confirms(
        approval: JSONValue?, sandbox: JSONValue?, permissions: SessionPermissionConfiguration, directory: URL,
    ) -> Bool {
        // Codex persists a disabled sandbox for full access; older resume replies may
        // echo that storage spelling instead of the app-server's dangerFullAccess spelling.
        let normalizedSandbox: JSONValue? = if permissions.sandboxMode == .fullAccess,
                                               sandbox == .object(["type": .string("disabled")]) {
            .object(["type": .string("dangerFullAccess")])
        } else {
            sandbox
        }
        let settings = ThreadSettings(
            model: "", effort: nil, approvalPolicy: approval, sandboxPolicy: normalizedSandbox,
        )
        return CodexPermissionUpdate.confirms(settings, permissions: permissions, directory: directory)
    }
}
