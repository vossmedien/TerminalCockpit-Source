import Foundation

public extension CodexAppServerClient {
    /// No request waits for an answer. Notification waits (the usage and quota monitors hold one
    /// all the time) do not count: `stop()` ends them and their callers reconnect.
    func hasOpenRequests() -> Bool {
        !pending.isEmpty
    }
}
